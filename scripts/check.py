"""Run from the repository root with Python 3.11+ and PyYAML."""
import json
import re
import subprocess
import tempfile
import urllib.request
from pathlib import Path

import yaml


class ChartLoader(yaml.SafeLoader):
    pass


# Prometheus CRD enums contain a bare =, a YAML 1.1 special scalar.
ChartLoader.add_constructor("tag:yaml.org,2002:value", ChartLoader.construct_scalar)

KUBE = "1.33.0"
ISTIO = "https://blob.istio.io/istio-release/charts"
STACK = "https://prometheus-community.github.io/helm-charts"
CRDS = [
    "https://raw.githubusercontent.com/istio/istio/1.26.2/manifests/charts/base/files/crd-all.gen.yaml",
    "https://raw.githubusercontent.com/argoproj/argo-cd/v3.0.6/manifests/crds/application-crd.yaml",
    "https://raw.githubusercontent.com/argoproj/argo-cd/v3.0.6/manifests/crds/appproject-crd.yaml",
    "https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/v0.82.2/example/prometheus-operator-crd/monitoring.coreos.com_podmonitors.yaml",
    "https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/v0.82.2/example/prometheus-operator-crd/monitoring.coreos.com_prometheusrules.yaml",
]

def run(*args, stdin=None):
    print("+", *map(str, args), flush=True)
    proc = subprocess.run(list(map(str, args)), text=True, encoding="utf-8", input=stdin, stdout=subprocess.PIPE)
    if proc.returncode:
        print(proc.stdout)
        proc.check_returncode()
    return proc.stdout

def strict(schema):
    if isinstance(schema, list):
        return [strict(item) for item in schema]
    if not isinstance(schema, dict):
        return schema
    out = {k: strict(v) for k, v in schema.items()}
    if out.get("properties") and not out.get("x-kubernetes-preserve-unknown-fields"):
        out.setdefault("additionalProperties", False)
    if out.get("x-kubernetes-int-or-string"):
        out["type"] = ["integer", "string"]
    return out

def schemas(tmp):
    # CRDs may omit the three fields implicitly supplied by the API server.
    base = "https://raw.githubusercontent.com/yannh/kubernetes-json-schema/master"
    with urllib.request.urlopen(f"{base}/v{KUBE}-standalone-strict/deployment-apps-v1.json", timeout=60) as response:
        metadata = json.load(response)["properties"]["metadata"]
    for url in CRDS:
        with urllib.request.urlopen(url, timeout=60) as response:
            for doc in yaml.safe_load_all(response.read()):
                if not doc or doc["kind"] != "CustomResourceDefinition":
                    continue
                spec = doc["spec"]
                for version in spec["versions"]:
                    if not version.get("served"):
                        continue
                    target = tmp / f"{spec['group']}-{spec['names']['kind'].lower()}-{version['name']}.json"
                    schema = strict(version["schema"]["openAPIV3Schema"])
                    schema["properties"].update({
                        "apiVersion": {"type": "string", "enum": [spec["group"] + "/" + version["name"]]},
                        "kind": {"type": "string", "enum": [spec["names"]["kind"]]},
                        "metadata": metadata,
                    })
                    schema["required"] = sorted(set(schema.get("required", [])) | {"apiVersion", "kind", "metadata", "spec"})
                    target.write_text(json.dumps(schema), encoding="utf-8")

def validate(text, tmp):
    local = str(tmp / "{{.Group}}-{{.ResourceKind}}-{{.ResourceAPIVersion}}.json")
    # JSON-compatible YAML is normalised before validation, including multi-doc files.
    docs = [o for o in yaml.safe_load_all(text) if o]
    assert docs
    print(run("kubeconform", "-strict", "-summary", "-kubernetes-version", KUBE,
              "-schema-location", "default", "-schema-location", local,
              stdin=yaml.safe_dump_all(docs, sort_keys=False)), flush=True)
    return docs

def check_values(folder, env):
    tf = Path(folder, "main.tf").read_text(encoding="utf-8")
    declared = dict(re.findall(r'variable "(\w+)"\s*\{\s*type\s*=\s*(\S+)', tf))
    values = {}
    for line in Path(folder, "envs", env+".tfvars").read_text(encoding="utf-8").splitlines():
        if line.strip():
            key, val = line.split("=", 1)
            values[key.strip()] = json.loads(val)
    assert set(values) == set(declared)
    for key, typ in declared.items():
        assert isinstance(values[key], {"string": str, "number": int, "list(string)": list}[typ])
        if typ == "list(string)":
            assert all(isinstance(z, str) for z in values[key])
    assert values["env"] == env
    return values

def check_platform(env, config):
    for chart, release, ns, values in [
        ("base", "istio-base", "istio-system", None),
        ("istiod", "istiod", "istio-system", f"istiod-{env}.yaml"),
        ("gateway", "istio-ingressgateway", "istio-ingress", f"gateway-{env}.yaml"),
        ("kube-prometheus-stack", "monitoring", "monitoring", config["monitoring_values"]),
    ]:
        stack = release == "monitoring"
        args = ["helm", "template", release, chart, "--repo", STACK if stack else ISTIO,
                "--version", "72.6.2" if stack else "1.26.2", "--namespace", ns,
                "--kube-version", KUBE]
        if values:
            args += ["-f", "infra/platform/"+values]
        if chart == "gateway":
            args += ["--set-string", "service.loadBalancerIP="+config["ingress_ip"]]
        if stack or chart == "base":
            args.append("--include-crds")
        objects = [d for d in yaml.load_all(run(*args), Loader=ChartLoader) if d]
        assert objects
        if stack:
            crds = {d["spec"]["names"]["kind"] for d in objects if d["kind"] == "CustomResourceDefinition"}
            assert {"Prometheus", "PodMonitor", "ServiceMonitor", "PrometheusRule"} <= crds
            assert any(o["kind"]=="Deployment" and "operator" in o["metadata"]["name"] for o in objects)
            prom = next(o["spec"] for o in objects if o["kind"] == "Prometheus")
            assert prom["version"] == "v3.4.0"
            assert prom["retention"] == ("35d" if env=="prod" else "2d")
            for key in ("podMonitorSelector", "ruleSelector"):
                assert prom[key]["matchLabels"]["stack"] == "chess"
        if chart == "istiod":
            assert any(o["kind"] == "Deployment" and o["metadata"]["name"] == "istiod" for o in objects)
        if chart == "gateway":
            pod = next(o["spec"]["template"] for o in objects if o["kind"]=="Deployment")
            assert pod["metadata"]["labels"]["istio"] == "ingressgateway"
            assert any(p["containerPort"]==15090 for p in pod["spec"]["containers"][0]["ports"])

def check_capacity(objects):
    from math import ceil
    hpa = next(o["spec"] for o in objects if o["kind"] == "HorizontalPodAutoscaler")
    metric = hpa["metrics"][0]["containerResource"]
    assert metric["name"] == "cpu" and metric["container"] == "gateway"
    deploy = next(o["spec"] for o in objects if o["kind"] == "Deployment"
                  and o["metadata"]["name"] == hpa["scaleTargetRef"]["name"])
    app = next(c for c in deploy["template"]["spec"]["containers"] if c["name"] == metric["container"])
    target = float(app["resources"]["requests"]["cpu"]) * metric["target"]["averageUtilization"] / 100
    base = (103711 * 200 + 200222 * 60) / 1e6
    peak = base + (350000 / 16) * (200 + 60 + 2500) / 1e6
    steady = max(ceil(base / target), ceil(1050000 / 70000))
    burst = max(ceil(peak / target), ceil(1400000 / 70000))
    assert hpa["minReplicas"] == 3 * ceil(steady / 2)
    assert hpa["maxReplicas"] == burst
    print(f"gateway: {base:.5f} -> {peak:.5f} CPU, {steady} steady, {burst} burst")


def check_recovery(tmp):
    prod = check_values("infra/terraform", "prod")
    dr = check_values("infra/terraform", "dr")
    assert prod["region"] != dr["region"] and len(set(dr["zones"])) == 3
    assert (dr["machine"], dr["nodes_per_zone"]) == (prod["machine"], prod["nodes_per_zone"])
    assert dr["project"] == prod["project"]
    assert f'gs://{prod["project"]}-chess-dr-eu1/chess/v1?AUTH=implicit' in Path("db/backup-prod.sql").read_text()
    assert dr["region"].upper() in Path("infra/terraform/backup.tf").read_text()
    for site, cloud, account in [("prod", prod, "crdb-backup"), ("dr", dr, "crdb-restore")]:
        args = ["-f", "deploy/data/values-prod.yaml", "--kube-version", KUBE]
        if site == "dr":
            args += ["-f", "deploy/data/values-dr.yaml"]
            print(run("helm", "lint", "deploy/data", "--strict", *args))
        objects = validate(run("helm", "template", "data", "deploy/data", "-n", "data", *args), tmp)
        nodes = [d["spec"] for d in objects if d["kind"] == "StatefulSet"
                 and d["metadata"]["name"].startswith("crdb-")]
        assert len(nodes) == 3
        zones = set()
        for node in nodes:
            pod = node["template"]["spec"]
            zone = pod["nodeSelector"]["topology.kubernetes.io/zone"]
            zones.add(zone)
            assert node["replicas"] == 16 and pod["serviceAccountName"] == account
            assert f'--locality=region={cloud["region"]},zone={zone}' in pod["containers"][0]["args"]
        assert zones == set(cloud["zones"])


def test_move_rules(tmp):
    # Keep fixtures outside the Kubernetes directories watched by Argo CD.
    rules = tmp / "chess-move.yaml"
    original = rules.read_text(encoding="utf-8")
    tests = []
    for name in ("burn.yaml", "month.yaml"):
        fixture = Path("tests/prometheus", name)
        dest = tmp / name
        dest.write_bytes(fixture.read_bytes())
        tests.append(dest)
    print(run("promtool", "test", "rules", *tests))

    # Negative control: the historical selector must break each window independently.
    for window in ("5m", "1h", "30d"):
        spec = yaml.safe_load(original)
        record = "chess:s1_latency_bad:ratio" + window
        rule, = (r for group in spec["groups"] for r in group["rules"] if r.get("record") == record)
        rule["expr"] = rule["expr"].replace('le="100.0"', 'le="100"')
        with tempfile.TemporaryDirectory() as work:
            folder = Path(work)
            (folder / rules.name).write_text(yaml.safe_dump(spec, allow_unicode=True), encoding="utf-8")
            fixture = tests[1] if window == "30d" else tests[0]
            target = folder / fixture.name
            target.write_bytes(fixture.read_bytes())
            result = subprocess.run(["promtool", "test", "rules", str(target)],
                                    capture_output=True, text=True, encoding="utf-8")
            output = result.stdout + result.stderr
            if result.returncode == 0 or record not in output:
                raise RuntimeError(f"Regression not detected for {record}: {output}")
            print(f"Negative control: old selector rejected for {record}")


def main():
    for command in [("helm","version","--short"), ("terraform","version"),
                    ("kubeconform","-v"), ("promtool","--version")]:
        print(run(*command))
    with tempfile.TemporaryDirectory() as dest:
        tmp = Path(dest)
        schemas(tmp)
        for folder in ("infra/terraform", "infra/platform"):
            print(run("terraform", "-chdir="+folder, "init", "-backend=false", "-input=false"))
            print(run("terraform", "-chdir="+folder, "validate"))
        for env in ["dev", "prod"]:
            cloud = check_values("infra/terraform", env)
            platform = check_values("infra/platform", env)
            assert cloud["nodes_per_zone"] == (20 if env=="prod" else 1)
            for name in ["chess", "data"]:
                chart = Path("deploy", name)
                values = chart / f"values-{env}.yaml"
                if name == "data":
                    assert yaml.safe_load(values.read_text(encoding="utf-8"))["zones"] == cloud["zones"]
                print(run("helm","lint",chart,"-f",values,"--kube-version",KUBE,"--strict"))
                objects = validate(run("helm","template",name,chart,"-n",name,"-f",values,
                                       "--kube-version",KUBE), tmp)
                if name == "chess":
                    kinds = [o["kind"] for o in objects]
                    assert kinds.count("Deployment")==4 and kinds.count("VirtualService")==3
                    assert kinds.count("HorizontalPodAutoscaler")==int(env=="prod")
                    if env == "prod":
                        check_capacity(objects)
                    assert kinds.count("PodDisruptionBudget")==4*int(env=="prod")
                else:
                    assert sum(x["spec"]["replicas"] for x in objects if x["kind"]=="StatefulSet")== (51 if env=="prod" else 2)
            validate(Path(f"deploy/argocd/{env}.yaml").read_text(encoding="utf-8"),tmp)
            check_platform(env, platform)
        check_recovery(tmp)
        for file in sorted(Path("monitoring").rglob("*.yaml")):
            for doc in validate(file.read_text(encoding="utf-8"),tmp):
                if doc["kind"]=="PrometheusRule":
                    raw = tmp / (doc["metadata"]["name"] + ".yaml")
                    raw.write_text(yaml.safe_dump(doc["spec"], allow_unicode=True))
                    print(run("promtool","check","rules",raw))
        test_move_rules(tmp)
        print("All checks passed")

if __name__ == "__main__":
    main()
