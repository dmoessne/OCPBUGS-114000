Reproducer helper for SNO
folder `sriov-setup` 
 - is for setting up SRIOV on a SNO (change `disableDrain: true` in `06-create-sno-operator.yaml` in case you use this on an MNO and mind the reboot)
 - `08-8VFs-create-SriovNetworkNodePolicy-netdevice-enp66s*` is targeting CX-6 cards, change them accordingly to your SR-IOV capable interfaces (and don't forget to change them accordingly also in the manifests of the theory's folder and NADs id you change the`resourceName` and you must alter `CIDEVICE_OPENSHIFT_IO_SRIOV_NETDEVICE_*` in the sts definitions in `theory/manifests`)

folder `theory` is containing
 - folder `manifests`
   - contains all needed artifacts to get up a namespace, role, rolebiding.. and sts to get the reproduction workload running (*again* don't forget to adjust `resourceName` accordigly in the NADs and also adjust the `PCIDEVICE_OPENSHIFT_IO_SRIOV_NETDEVICE_*` so they match your interface names/OCPs allocation ( `oc get node -o yaml |grep -A 10 allocat`)
- folder `reproducer`
  - for restarting the pods created by the sts and counting issues 
