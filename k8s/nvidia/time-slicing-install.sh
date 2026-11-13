#!/usr/bin/env bash
# Install the NVIDIA GPU stack with GPU time-slicing enabled.
#
# Prerequisite: apply k8s/nvidia/nvidia-values.yaml first - it creates the
# "nvidia" RuntimeClass and the nvidia-plugin-config ConfigMap referenced by
# the device plugin below.
set -euo pipefail

# Static NVIDIA device plugin manifest
kubectl create -f https://raw.githubusercontent.com/NVIDIA/k8s-device-plugin/v0.19.3/deployments/static/nvidia-device-plugin.yml

# NVIDIA GPU Operator
helm repo add nvidia https://helm.ngc.nvidia.com/nvidia
helm repo update
helm install --wait --generate-name \
  -n gpu-operator --create-namespace \
  nvidia/gpu-operator

# Official NVIDIA device plugin Helm repository
helm repo add nvdp https://nvidia.github.io/k8s-device-plugin
helm repo update

# Node Feature Discovery (required for time-slicing)
helm repo add nfd https://kubernetes-sigs.github.io/node-feature-discovery/charts
helm repo update
helm upgrade --install node-feature-discovery nfd/node-feature-discovery \
  --namespace node-feature-discovery --create-namespace \
  --set worker.config.core.labelSources="{kernel,pci}"

# Device plugin with the time-slicing config
helm upgrade -i nvidia-device-plugin nvdp/nvidia-device-plugin \
  --namespace nvidia-device-plugin \
  --set gfd.enabled=true \
  --set config.name=nvidia-plugin-config \
  --set config.default=time-slicing-config \
  --set runtimeClassName=nvidia \
  --set cdi.enabled=false \
  --set driver.enabled=false
