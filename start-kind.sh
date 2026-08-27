cat << 'EOF' > ~/start-kind.sh
#!/bin/bash
echo "Attivazione nodi Kind..."
docker start tesi-cluster-control-plane tesi-cluster-worker 2>/dev/null

echo "Attesa nodi Ready..."
kubectl wait --for=condition=Ready nodes --all --timeout=60s

echo "Riavvio morbido dei pod OpenProject..."
kubectl rollout restart deployment/openproject-web -n openproject
kubectl rollout restart deployment/openproject-worker-default -n openproject
EOF

chmod +x ~/start-kind.sh