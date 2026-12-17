for vmid in $(pvesh get /cluster/resources --type vm --output-format json | jq -r '.[] | .vmid'); do
  cfg=$(pvesh get /nodes/localhost/qemu/${vmid}/config --output-format json);
  tags=$(echo "$cfg" | jq -r 'to_entries[] | select(.key | startswith("net")) | .value' | grep -oE '(tag=[0-9]+|trun
ks=[0-9;]+)');
  if [ -n "$tags" ]; then
    echo "VM $vmid: $tags";
  fi;
done
