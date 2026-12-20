terraform {
  required_version = ">= 1.10.0, < 2.0.0"
  backend "gcs" {}
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "2.17.0"
    }
  }
}

variable "context" { type = string }
variable "kubeconfig" { type = string }
variable "monitoring_values" { type = string }
variable "env" { type = string }
variable "ingress_ip" { type = string }

provider "helm" {
  kubernetes {
    config_path    = pathexpand(var.kubeconfig)
    config_context = var.context
  }
}

resource "helm_release" "base" {
  name             = "istio-base"
  repository       = "https://istio-release.storage.googleapis.com/charts"
  chart            = "base"
  version          = "1.26.2"
  namespace        = "istio-system"
  create_namespace = true
}

resource "helm_release" "pilot" {
  name             = "istiod"
  repository       = "https://istio-release.storage.googleapis.com/charts"
  chart            = "istiod"
  version          = "1.26.2"
  namespace        = "istio-system"
  create_namespace = true
  values           = [file("${path.module}/istiod-${var.env}.yaml")]
  depends_on       = [helm_release.base]
}

resource "helm_release" "edge" {
  name             = "istio-ingressgateway"
  repository       = "https://istio-release.storage.googleapis.com/charts"
  chart            = "gateway"
  version          = "1.26.2"
  namespace        = "istio-ingress"
  create_namespace = true
  values           = [file("${path.module}/gateway-${var.env}.yaml"), yamlencode({ service = { loadBalancerIP = var.ingress_ip } })]
  depends_on       = [helm_release.pilot]
}

resource "helm_release" "monitoring" {
  name             = "monitoring"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "72.6.2"
  namespace        = "monitoring"
  create_namespace = true
  values           = [file("${path.module}/${var.monitoring_values}")]
  depends_on       = [helm_release.base]
}
