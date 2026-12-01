#cloud-config
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# cloud-init user-data for every OnPremises cluster node. Rendered by
# dev/onprem/scripts/vms-up.sh (envsubst) into dev/onprem/state/cloud-init.yaml and passed to
# `multipass launch --cloud-init -` on stdin (a file path could be unreadable by the snap).
# Runs on the first boot only: `onprem:nuke` deletes the VMs together with the key and CA.

users:
  # Multipass's own user: `multipass shell/exec` log in with it.
  - default
  # Login user for furyctl/Ansible: dedicated key, reached by IP.
  - name: ${ONPREM_SSH_USER}
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: true
    ssh_authorized_keys:
      - ${ONPREM_SSH_PUBKEY}

# Dev CA in the system trust store: the API server reads it (oidc.ca_file) to trust Dex.
write_files:
  - path: /usr/local/share/ca-certificates/sd-ui-dev-ca.crt
    encoding: b64
    content: ${CA_B64}
    permissions: "0644"

runcmd:
  - [update-ca-certificates]
