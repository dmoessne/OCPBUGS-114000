# Pairing-ambiguity proof-of-concept image (case 04522659, "theory1").
# Deliberately minimal: this only compares two strings (the container's own
# device-plugin PCI grant vs. Multus's live network-status annotation for the
# same pod), so it needs no privileged SecurityContext, no hugepages, no
# DPDK/mlx5 PMD -- just curl+jq against the in-cluster API server using the
# pod's own ServiceAccount token.
FROM registry.access.redhat.com/ubi9/ubi:9.8

# curl is intentionally NOT listed here: ubi9 ships curl-minimal, which
# conflicts with the full curl package but already supports HTTPS, which is
# all this image needs to talk to the in-cluster API server.
RUN dnf install -y jq && dnf clean all

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
