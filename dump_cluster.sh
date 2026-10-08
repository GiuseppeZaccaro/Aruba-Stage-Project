echo "=== 1. HELM RELEASES ==="
helm list -A

echo -e "\n=== 2. PERSISTENZA (PV & PVC) ==="
kubectl get pv,pvc -A -o wide

echo -e "\n=== 3. ARGO EVENTS (EventBus, EventSource, Sensor) ==="
kubectl get eventbus,eventsource,sensor -A -o wide

echo -e "\n=== 4. POD E SERVICES (OP, N8N, ARGO) ==="
kubectl get pods,svc -n openproject -o wide
kubectl get pods,svc -n n8n -o wide
kubectl get pods,svc -n argo-events -o wide
