#!/bin/bash
# Outbound allowlist for the sandbox, after the firewall of Claude Code's reference dev
# container: loopback (the test servers), DNS, and HTTPS to the hosts below. Everything else,
# GitHub and Hugging Face included, is refused. Nothing listens for the outside (compose.yml
# publishes no port).
#
# ALLOW_DOMAINS (sandbox/.env) adds hosts, e.g. "pypi.org files.pythonhosted.org" for a pip
# install. The names are resolved once, at container start: restart the container after a
# change, or when a host's addresses moved.
#
# Other agents (sandbox/hermes/) set these instead of the Anthropic defaults:
#   FIREWALL_DOMAINS    the HTTPS hosts always allowed (default: Anthropic's)
#   ALLOW_ENDPOINTS     host:port pairs on any port, e.g. a local model server
#                       "host.docker.internal:8080 100.101.102.103:8080"
#   FIREWALL_CHECK_URL  a URL that must answer once the rules are in (empty: no check)
set -euo pipefail

domains="${FIREWALL_DOMAINS-api.anthropic.com claude.ai claude.com console.anthropic.com platform.claude.com} ${ALLOW_DOMAINS:-}"
endpoints="${ALLOW_ENDPOINTS:-}"
check_url="${FIREWALL_CHECK_URL-https://api.anthropic.com}"

iptables -F INPUT
iptables -F OUTPUT
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP
iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT
iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
# DNS (Docker's resolver forwards from inside the container). A name lookup can still carry
# a few bytes out: accepted here, as in the reference container.
iptables -A OUTPUT -p udp --dport 53 -j ACCEPT
iptables -A OUTPUT -p tcp --dport 53 -j ACCEPT

for domain in $domains; do
	ips=$(getent ahostsv4 "$domain" | awk '{print $1}' | sort -u || true)
	if [ -z "$ips" ]; then
		echo "firewall: cannot resolve $domain, left out" >&2
		continue
	fi
	for ip in $ips; do
		iptables -A OUTPUT -p tcp -d "$ip" --dport 443 -j ACCEPT
	done
done
for endpoint in $endpoints; do
	host=${endpoint%:*} port=${endpoint##*:}
	case "$port" in '' | *[!0-9]*) echo "firewall: '$endpoint' is not host:port, left out" >&2; continue ;; esac
	ips=$(getent ahostsv4 "$host" | awk '{print $1}' | sort -u || true)
	if [ -z "$ips" ]; then
		echo "firewall: cannot resolve $host, left out" >&2
		continue
	fi
	for ip in $ips; do
		iptables -A OUTPUT -p tcp -d "$ip" --dport "$port" -j ACCEPT
	done
done
# Refuse (not drop) the rest, so that a blocked call fails at once instead of timing out.
iptables -A OUTPUT -j REJECT --reject-with icmp-admin-prohibited

if command -v ip6tables > /dev/null && ip6tables -L > /dev/null 2>&1; then
	ip6tables -F INPUT
	ip6tables -F OUTPUT
	ip6tables -P INPUT DROP
	ip6tables -P FORWARD DROP
	ip6tables -P OUTPUT DROP
	ip6tables -A INPUT -i lo -j ACCEPT
	ip6tables -A OUTPUT -o lo -j ACCEPT
fi

# Check both ways: an allowed host answers, any other does not.
if curl -s --max-time 5 -o /dev/null https://example.com; then
	echo "firewall: example.com is reachable, the allowlist is not working" >&2
	exit 1
fi
if [ -n "$check_url" ]; then
	code=$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' "$check_url" || true)
	if [ "$code" = 000 ]; then
		echo "firewall: $check_url is not reachable" >&2
		exit 1
	fi
fi
echo "firewall: outbound limited to loopback, DNS and https://{$(echo "$domains" | xargs | tr ' ' ',')}" \
	"${endpoints:+and $(echo "$endpoints" | xargs)}"
