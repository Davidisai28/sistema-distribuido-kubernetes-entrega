#!/bin/sh
set -eu
case "$NODE_NAME" in
  ''|*[!A-Za-z0-9.-]*) exit 1 ;;
esac
sed "s/NODE_NAME/$NODE_NAME/g" /agent-config/ossec.conf >/var/ossec/etc/ossec.conf
install -m 0640 -o root -g wazuh /agent-enrollment/authd.pass /var/ossec/etc/authd.pass
install -m 0644 /agent-enrollment/ca.pem /var/ossec/etc/enrollment-ca.pem
shutdown() { /var/ossec/bin/wazuh-control stop; exit 0; }
trap shutdown TERM INT
/var/ossec/bin/wazuh-control start
while sleep 60 & wait "$!"; do
  /var/ossec/bin/wazuh-control status | grep -q 'wazuh-agentd is running' || exit 1
done
