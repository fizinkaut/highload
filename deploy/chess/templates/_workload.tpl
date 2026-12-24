{{- define "chess.workload" -}}
{{- $name := .Chart.Name -}}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ $name }}
spec:
  {{- if not .Values.autoscale }}
  replicas: {{ .Values.replicas }}
  {{- end }}
  strategy:
    rollingUpdate: {maxUnavailable: 0, maxSurge: 1}
  selector:
    matchLabels: {app: {{ $name }}}
  template:
    metadata:
      labels:
        app: {{ $name }}
        chess.io/observe: "true"
        sidecar.istio.io/inject: "true"
      annotations:
        sidecar.istio.io/nativeSidecar: "true"
        sidecar.istio.io/proxyCPU: "100m"
        sidecar.istio.io/proxyMemory: "128Mi"
        prometheus.istio.io/merge-metrics: "false"
        proxy.istio.io/config: '{"holdApplicationUntilProxyStarts":true,"terminationDrainDuration":"10s"}'
    spec:
      terminationGracePeriodSeconds: 100
      automountServiceAccountToken: false
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: DoNotSchedule
          labelSelector: {matchLabels: {app: {{ $name }}}}
      containers:
        - name: {{ $name }}
          image: {{ .Values.image | quote }}
          resources:
            {{- toYaml .Values.resources | nindent 12 }}
          ports:
            {{- if .Values.port }}
            - name: {{ if eq $name "gateway" }}http{{ else }}grpc{{ end }}
              containerPort: {{ .Values.port }}
            {{- end }}
            - {name: metrics, containerPort: 9091}
          startupProbe:
            httpGet: {path: /ready, port: metrics}
            periodSeconds: 3
            failureThreshold: 40
          readinessProbe:
            httpGet: {path: /ready, port: metrics}
            periodSeconds: 2
            failureThreshold: 1
          livenessProbe:
            httpGet: {path: /live, port: metrics}
            periodSeconds: 10
          lifecycle:
            preStop:
              httpGet: {path: /drain, port: metrics}
          env:
            - {name: ENVIRONMENT, value: {{ .Values.global.environment | quote }}}
            - {name: MAX_DRAIN_SECONDS, value: "75"}
            - {name: GRPC_ENABLE_RETRIES, value: "false"}
            {{- if eq $name "gateway" }}
            - {name: PLAY_ADDR, value: "play-service:9090"}
            - {name: VIEW_ADDR, value: "view-service:9090"}
            {{- else }}
            - {name: SQL_ADDRESS, value: {{ .Values.global.db | quote }}}
            - {name: KAFKA_BOOTSTRAP_SERVERS, value: {{ .Values.global.brokers | quote }}}
            - {name: TLS_DIR, value: /run/chess}
          volumeMounts:
            - {name: credentials, mountPath: /run/chess, readOnly: true}
      volumes:
        - name: credentials
          secret: {secretName: {{ $name }}-client}
            {{- end }}
{{ if .Values.port }}
---
apiVersion: v1
kind: Service
metadata:
  name: {{ $name }}
spec:
  selector: {app: {{ $name }}}
  ports:
    - name: {{ if eq $name "gateway" }}http{{ else }}grpc{{ end }}
      port: {{ .Values.port }}
      targetPort: {{ .Values.port }}
{{ end }}
{{ if .Values.pdb }}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ $name }}
spec:
  maxUnavailable: 1
  selector: {matchLabels: {app: {{ $name }}}}
{{ end }}
{{ if .Values.autoscale }}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ $name }}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: {{ $name }}}
  minReplicas: {{ .Values.replicas }}
  maxReplicas: 36
  metrics:
    - type: ContainerResource
      containerResource:
        name: cpu
        container: {{ $name }}
        target: {type: Utilization, averageUtilization: 65}
{{ end }}
{{- end -}}
