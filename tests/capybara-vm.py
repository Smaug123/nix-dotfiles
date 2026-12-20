import json
import shlex


def get_json(url: str) -> dict:
    return json.loads(
        capybara.succeed(f"curl --fail --silent --show-error {shlex.quote(url)}")
    )


start_all()

with subtest("boot and activate Patrick's home"):
    capybara.wait_for_unit("multi-user.target")
    for unit in ["NetworkManager", "sshd", "home-manager-patrick"]:
        capybara.wait_for_unit(f"{unit}.service")

    assert capybara.succeed("hostname").strip() == "capybara"
    groups = capybara.succeed("id -nG patrick").split()
    assert {"wheel", "networkmanager"} <= set(groups), groups
    assert capybara.succeed("getent passwd patrick").strip().endswith("/bin/zsh")
    capybara.succeed(
        "test -s /home/patrick/.config/sway/config",
        "test -s /home/patrick/.config/waybar/config",
        "su - patrick -c 'git config --get user.name | grep -qx Smaug123'",
    )

with subtest("the observability services become ready"):
    for unit in [
        "grafana",
        "loki",
        "tempo",
        "mimir",
        "alloy",
        "prometheus-node-exporter",
    ]:
        capybara.wait_for_unit(f"{unit}.service")

    for port, path in [
        (3000, "/api/health"),
        (3100, "/ready"),
        (3200, "/ready"),
        (9009, "/ready"),
        (12345, "/-/ready"),
        (9100, "/metrics"),
    ]:
        capybara.wait_until_succeeds(
            f"curl --fail --silent --show-error http://127.0.0.1:{port}{path}",
            timeout=300,
        )
    assert get_json("http://127.0.0.1:3000/api/health")["database"] == "ok"

with subtest("Grafana provisions its datasources and keeps its generated secrets"):
    secret_dir = "/var/lib/grafana/secrets"
    capybara.succeed(
        f"test \"$(stat -c '%a %U %G' {secret_dir})\" = '700 grafana grafana'"
    )
    for name in ["admin-password", "secret-key"]:
        capybara.succeed(
            f"test \"$(stat -c '%a %U %G %s' {secret_dir}/{name})\" = '400 grafana grafana 64'"
        )
    # Keep credentials inside the guest; the test driver's log only sees the command and response.
    datasources = json.loads(
        capybara.succeed(
            'curl --fail --silent --show-error --user "admin:$(cat /var/lib/grafana/secrets/admin-password)" '
            "http://127.0.0.1:3000/api/datasources"
        )
    )
    assert {source["name"]: source["url"] for source in datasources} == {
        "Loki": "http://127.0.0.1:3100",
        "Mimir": "http://127.0.0.1:9009/prometheus",
        "Tempo": "http://127.0.0.1:3200",
    }, datasources
    capybara.succeed(
        f"sha256sum {secret_dir}/admin-password {secret_dir}/secret-key > /tmp/grafana-secrets.sha256"
    )
    capybara.succeed("systemctl restart grafana.service")
    capybara.wait_until_succeeds(
        "curl --fail --silent http://127.0.0.1:3000/api/health"
    )
    capybara.succeed("sha256sum --check /tmp/grafana-secrets.sha256")

with subtest("Alloy scrapes the node exporter and sends metrics to Mimir"):
    # Query the stored samples, so a running Alloy with broken scraping/remote_write fails too.
    query = shlex.quote('query=node_uname_info{job="node",nodename="capybara"}')
    capybara.wait_until_succeeds(
        "curl --fail --silent --get http://127.0.0.1:9009/prometheus/api/v1/query "
        f"--data-urlencode {query} > /tmp/node-metrics.json "
        "&& jq --exit-status '.status == \"success\" and (.data.result | length > 0)' /tmp/node-metrics.json",
        timeout=300,
    )

with subtest("Alloy forwards new journal entries to Loki"):
    capybara.succeed(
        "systemd-run --unit=vm-log-probe --wait /run/current-system/sw/bin/echo capybara-vm-journal-probe"
    )
    query = shlex.quote(
        'query={job="systemd-journal",host="capybara",unit="vm-log-probe.service"} |= "capybara-vm-journal-probe"'
    )
    capybara.wait_until_succeeds(
        "curl --fail --silent --get http://127.0.0.1:3100/loki/api/v1/query_range "
        f"--data-urlencode {query} > /tmp/journal-logs.json "
        "&& jq --exit-status '.status == \"success\" and (.data.result | length > 0)' /tmp/journal-logs.json",
        timeout=180,
    )

with subtest("no system services failed"):
    failed = capybara.succeed("systemctl --failed --no-legend --plain").strip()
    assert not failed, failed
