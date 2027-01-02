# Pipelock: AI Agent Security Proxy

[Pipelock](https://github.com/pipelab-org/pipelock) is an optional security proxy that scans AI agent traffic flowing through Sure. It protects against secret exfiltration, prompt injection, and tool poisoning.

## What Pipelock does

Pipelock runs as a separate proxy service alongside Sure with two listeners:

| Listener | Port | Direction | What it scans |
|----------|------|-----------|---------------|
| Forward proxy | 8888 | Outbound (Sure to LLM) | Destination, SSRF, rate, budget, CONNECT-header DLP, and receipt controls for HTTPS tunnels |
| MCP reverse proxy | 8889 | Inbound (agent to Sure /mcp) | Prompt injection, tool poisoning, DLP |

### Forward proxy (outbound)

When `HTTPS_PROXY=http://pipelock:8888` is set, outbound HTTPS requests from clients that honor the variable are routed through Pipelock. The default Sure examples don't configure TLS interception, so Pipelock can control the tunnel destination and connection but can't read encrypted request or response bodies. Body scanning requires TLS interception plus installing Pipelock's CA in the client container.

The Compose example and the Helm chart set both `HTTP_PROXY` and `HTTPS_PROXY`, so most of Sure's outgoing requests use Pipelock, including bank syncs and calls to remote AI providers. Calls to hosts listed in `NO_PROXY` go direct: in the Compose example that includes the bundled `ollama` and `openclaw` services, and in the Helm chart any `.svc.cluster.local` host. A few other connections also go direct; see [Sending outbound traffic through a proxy](docker.md#sending-outbound-traffic-through-a-proxy-optional) for the list. Docker Compose doesn't enforce a network route that prevents bypass.

### MCP reverse proxy (inbound)

External AI assistants that call Sure's `/mcp` endpoint should connect through Pipelock on port 8889 instead of directly to port 3000. Pipelock scans:

- Tool call arguments (DLP, shell obfuscation detection)
- Tool responses (injection payloads)
- Session binding (detects tool inventory manipulation)
- Tool call chains (multi-step attack patterns like recon then exfil)

## Upgrading from 3.8

- On Helm, update or remove any explicit `pipelock.image.tag` override left from the 3.8 values example before upgrading, or it overrides the chart's 3.10.0 default and keeps Pipelock on 3.8.0.
- If you mount a shared evidence directory for signed action receipts, back up your evidence and stop every Pipelock proxy sharing that recorder directory before upgrading or rolling back. Stop the Compose service (`docker compose -f compose.ai.yml stop pipelock`) before replacing the image; on Helm, scale the Pipelock Deployment to `0` replicas and wait for that release's Pipelock pods (`app.kubernetes.io/component=pipelock,app.kubernetes.io/instance=<release>`) to terminate before running `helm upgrade` (which restores the configured replica count), because the Deployment uses Kubernetes' default rolling update strategy and allows up to 600 seconds for shutdown.
- Pipelock 3.10.0 fixes a balanced-mode regression where an ordinary Sure tool result could prevent a later authorized write. Test a read followed by a write after upgrading. Check the JSON-RPC response for errors even when the HTTP status is 200.
- Sure explicitly enables built-in prompt-injection wording rules to retain its existing checks. If you upgrade Docker Compose while keeping an existing `./pipelock.example.yaml`, merge `prompt_injection_detection: { enabled: true }` into that file before recreating Pipelock rather than overwriting your customizations, or Pipelock 3.10.0 turns built-in wording rules off. For request bodies Pipelock can inspect, `warn` now logs and forwards prompt-injection wording that 3.8 could block. To block those requests, keep enforcement enabled and set `request_body_scanning.action` to `block`. The default HTTPS tunnel doesn't expose request bodies to the proxy.

## Docker Compose setup

The `compose.example.ai.yml` file includes Pipelock. To use it:

1. Download the compose file and Pipelock config:
   ```bash
   curl -fsSL -o compose.ai.yml https://github.com/we-promise/sure/releases/latest/download/compose.example.ai.yml
   curl -fsSL -o pipelock.example.yaml https://github.com/we-promise/sure/releases/latest/download/pipelock.example.yaml
   ```

2. Make sure `.env` has a `SECRET_KEY_BASE` unique to your install; the stack will not start without one. On a new install, set one as described in [Configure your environment](docker.md#step-3-required-configure-your-environment). An existing install keeps the key it already runs with; see [Upgrading an install that is already running](docker.md#upgrading-an-install-that-is-already-running-keep-your-secret_key_base).

3. Start the stack:
   ```bash
   docker compose -f compose.ai.yml up -d
   ```

4. Verify Pipelock is healthy:
   ```bash
   docker compose -f compose.ai.yml ps pipelock
   # Should show "healthy"
   ```

5. Optional: enable signed action receipts.

   Pipelock's flight recorder is on by default, but it writes nothing until it has a writable evidence directory and a receipt-signing key. Create the directories yourself first (so they are owned by your host user, not root), then generate the key with the Pipelock image so you do not need the binary installed locally:

   ```bash
   mkdir -p pipelock-evidence pipelock-keys
   # --out must be an absolute path inside the container. The key is written
   # 0600 owned by uid 1000, which is the user the Pipelock proxy runs as.
   docker run --rm -v "$PWD/pipelock-keys:/keys" ghcr.io/pipelab-org/pipelock:3.10.0@sha256:0504fbea32749f91f299c0034fbd4f7e52deecb9ac24818ae81504343260c744 \
     signing key generate --purpose receipt-signing --out /keys/flight-recorder-signing.key --id sure-compose
   ```

   If your host user is not uid 1000, use this variant instead so the mounted key and evidence directory are readable and writable by the same user that runs the Pipelock service. `compose.example.ai.yml` already has `user: "${PIPELOCK_UID:-1000}:${PIPELOCK_GID:-1000}"` on the `pipelock` service, so export those variables in the same shell before restarting, or put them in your `.env` file:

   ```bash
   export PIPELOCK_UID="$(id -u)" PIPELOCK_GID="$(id -g)"
   docker run --rm --user "$PIPELOCK_UID:$PIPELOCK_GID" -v "$PWD/pipelock-keys:/keys" ghcr.io/pipelab-org/pipelock:3.10.0@sha256:0504fbea32749f91f299c0034fbd4f7e52deecb9ac24818ae81504343260c744 \
     signing key generate --purpose receipt-signing --out /keys/flight-recorder-signing.key --id sure-compose
   ```

   Then uncomment the `pipelock-evidence` and `pipelock-keys` volume mounts in `compose.example.ai.yml`, uncomment `flight_recorder.dir` and `flight_recorder.signing_key_path` in `pipelock.example.yaml`, and restart Pipelock from the same shell if you exported `PIPELOCK_UID` and `PIPELOCK_GID`:

   ```bash
   docker compose -f compose.ai.yml restart pipelock
   ```

   Print the public verifier key when you need to hand receipts to another system:

   ```bash
   docker compose -f compose.ai.yml exec pipelock /pipelock signing pubkey --config /etc/pipelock/pipelock.yaml
   ```

### Connecting external AI agents

External agents should use the MCP reverse proxy port:

```text
http://your-server:8889
```

Sure requires a bearer token. See [MCP authentication](mcp.md) for OAuth and static token options. For a static token, set these values in your `.env`:

```bash
MCP_API_TOKEN=generate-a-random-token
MCP_USER_EMAIL=your@email.com
```

### MCP listener authentication

Pipelock 3.2 and later refuse to start a non-loopback MCP listener unless it has a listener token or the `--mcp-allow-unauthenticated` acknowledgement. The example uses the acknowledgement: Sure's `/mcp` still requires its own token, `/mcp` is already reachable on port 3000, and OAuth-only MCP clients can't send the extra header a listener token needs.

To require a listener token in Docker Compose:

1. Generate it so that only its owner can read it (Pipelock rejects world-readable token files): `(umask 077; openssl rand -hex 32 > pipelock-mcp-listener.token)`
2. Pipelock runs as uid/gid 1000 and must be able to read the file. On Linux, if your user isn't 1000, set `PIPELOCK_UID` and `PIPELOCK_GID` in `.env` to the numbers `id -u` and `id -g` print.
3. Mount it on the `pipelock` service: `- ./pipelock-mcp-listener.token:/run/pipelock/mcp-listener.token:ro`
4. Replace `--mcp-allow-unauthenticated` with `--mcp-auth-token-file` and `/run/pipelock/mcp-listener.token`.
5. Recreate Pipelock so the new user, mount and flag take effect: `docker compose -f compose.ai.yml up -d pipelock`

In Helm, set `pipelock.mcpProxy.authTokenSecret.name` to a Secret holding the token (key `token`, or set `authTokenSecret.key`). The pod's `fsGroup` (1000 by default) is what lets Pipelock read the mounted Secret; keep it if you override `podSecurityContext`.

Clients then send `Proxy-Authorization: Bearer <listener token>` alongside their usual `Authorization: Bearer <MCP_API_TOKEN>` for Sure. Without the listener token Pipelock answers `407 Proxy Authentication Required`.

### Running without Pipelock

To use `compose.example.ai.yml` without Pipelock, remove the `pipelock` service and its `depends_on` entries from `web` and `worker`, then unset the proxy env vars (`HTTPS_PROXY`, `HTTP_PROXY`). To use a different proxy instead, change their values; see [Sending outbound traffic through a proxy](docker.md#sending-outbound-traffic-through-a-proxy-optional).

Or use the standard `compose.example.yml` which does not include Pipelock.

## Helm (Kubernetes) setup

Enable Pipelock in your Helm values:

```yaml
pipelock:
  enabled: true
  image:
    tag: "3.10.0@sha256:0504fbea32749f91f299c0034fbd4f7e52deecb9ac24818ae81504343260c744"
  mode: balanced
```

This creates a separate Deployment, Service, and ConfigMap. The chart auto-injects `HTTPS_PROXY`/`HTTP_PROXY`/`NO_PROXY` into web and worker pods.

Sure pins Pipelock 3.10.0 by tag and multi-architecture image digest. Read the [Pipelock release notes](https://github.com/pipelab-org/pipelock/releases/tag/v3.10.0) before overriding that pin.

### Signed action receipts

Pipelock can write hash-chained, Ed25519-signed receipts for proxied decisions. This is the audit trail that proves what crossed the Pipelock boundary and what policy verdict was applied.

The chart exposes `pipelock.flightRecorder`, but recording is inert until you mount both storage and a signing key:

```bash
# --out must be an absolute path; "$PWD/..." writes the key into the current directory.
pipelock signing key generate --purpose receipt-signing --out "$PWD/flight-recorder-signing.key" --id sure-k8s
kubectl create namespace sure
kubectl create secret generic sure-pipelock-receipts \
  --namespace sure \
  --from-file=flight-recorder-signing.key=./flight-recorder-signing.key
```

If you don't have the `pipelock` binary installed, generate the key with the pinned image instead: `docker run --rm -v "$PWD:/out" ghcr.io/pipelab-org/pipelock:3.10.0@sha256:0504fbea32749f91f299c0034fbd4f7e52deecb9ac24818ae81504343260c744 signing key generate --purpose receipt-signing --out /out/flight-recorder-signing.key --id sure-k8s`.

Example Helm values using an existing PVC named `sure-pipelock-evidence`:

The example uses the [recommended memory minimum for writing receipts](https://github.com/pipelab-org/pipelock/blob/v3.10.0/docs/performance.md). Concurrent large responses need more memory.

```yaml
pipelock:
  enabled: true
  # Size for concurrent large responses if needed.
  resources:
    requests:
      memory: 160Mi
    limits:
      memory: 256Mi
  flightRecorder:
    enabled: true
    dir: /var/lib/pipelock/evidence
    signingKeyPath: /run/secrets/pipelock/flight-recorder-signing.key
    requireReceipts: false
    redact: true
  extraVolumes:
    - name: pipelock-evidence
      persistentVolumeClaim:
        claimName: sure-pipelock-evidence
    - name: pipelock-receipt-key
      secret:
        secretName: sure-pipelock-receipts
        # 0440 (group-read), not 0400: the chart runs Pipelock as uid 1000 with
        # fsGroup 1000, so the secret file is owned root:1000. A 0400 file would
        # be unreadable by the non-root process and Pipelock would crash on
        # startup with a key-load error. 0440 lets the fsGroup read it.
        defaultMode: 0440
  extraVolumeMounts:
    - name: pipelock-evidence
      mountPath: /var/lib/pipelock/evidence
    - name: pipelock-receipt-key
      # Do not mount this under /etc/pipelock; the chart already mounts the
      # Pipelock ConfigMap there.
      mountPath: /run/secrets/pipelock
      readOnly: true
```

Keep `requireReceipts: false` until you have confirmed receipts are being written. Turning it on makes allow-path receipt emission fail closed: if Pipelock cannot sign or write the receipt, the request is blocked before egress.

### Exposing MCP to external agents (Kubernetes)

In Kubernetes, external agents cannot reach the MCP port by default. Enable the Pipelock Ingress:

```yaml
pipelock:
  enabled: true
  ingress:
    enabled: true
    className: nginx
    hosts:
      - host: pipelock.example.com
        paths:
          - path: /
            pathType: Prefix
    tls:
      - hosts: [pipelock.example.com]
        secretName: pipelock-tls
```

Or port-forward for testing:

```bash
kubectl port-forward svc/sure-pipelock 8889:8889 -n sure
```

### Monitoring

Enable the ServiceMonitor for Prometheus scraping:

```yaml
pipelock:
  serviceMonitor:
    enabled: true
    interval: 30s
    additionalLabels:
      release: prometheus
```

Pipelock 3.8 and later serve `/metrics` and `/stats` only on a dedicated listener, never on the forward proxy port (8888). The ServiceMonitor turns that listener on at port 9091 (`pipelock.metrics.port`); set `pipelock.metrics.enabled: true` to expose it without one. The listener has no authentication, so restrict access with a NetworkPolicy. In Docker Compose, set `metrics_listen` in `pipelock.example.yaml` and publish that port.

### Eviction protection

For production, enable the PodDisruptionBudget:

```yaml
pipelock:
  pdb:
    enabled: true
    maxUnavailable: 1
```

See the [Helm chart README](../../charts/sure/README.md#pipelock-ai-agent-security-proxy) for all configuration options.

## Pipelock configuration file

The `pipelock.example.yaml` file (Docker Compose) or ConfigMap (Helm) controls scanning behavior. Key sections:

| Section | What it controls |
|---------|-----------------|
| `mode` | `strict` (block threats), `balanced` (warn + block critical), `audit` (log only) |
| `trusted_domains` | Allow internal services whose public DNS resolves to private IPs |
| `forward_proxy` | Outbound HTTPS tunnel controls and connection timeouts |
| `dlp` | Data loss prevention (scan env vars, built-in patterns) |
| `request_body_scanning` | Scan cleartext HTTP, reverse-proxy, and WebSocket request bodies; HTTPS bodies require TLS interception |
| `response_scanning` | Scan readable responses for prompt injection; HTTPS tunnel responses require TLS interception |
| `mcp_input_scanning` | Scan inbound MCP requests |
| `mcp_tool_scanning` | Validate tool calls, detect drift |
| `mcp_tool_policy` | Pre-execution rules, shell obfuscation, redirect profiles |
| `mcp_session_binding` | Pin tool inventory, detect manipulation |
| `tool_chain_detection` | Multi-step attack patterns |
| `websocket_proxy` | WebSocket frame scanning (disabled by default) |
| `health_watchdog` | Wedge-detection on subsystem heartbeats, returns 503 on stall (pipelock 2.4+) |
| `flight_recorder` | Signed action receipts and hash-chained evidence (inert until storage + signing key are mounted) |
| `logging` | Output format (json/text), verbosity |

For the Helm chart, most sections are configurable via `values.yaml`. For additional sections not covered by structured values (session profiling, data budgets, kill switch, sandbox, reverse proxy, adaptive enforcement, request policy, redaction), use the `extraConfig` escape hatch:

```yaml
pipelock:
  extraConfig:
    session_profiling:
      enabled: true
      max_sessions: 1000
```

## Modes

| Mode | Behavior | Use case |
|------|----------|----------|
| `strict` | Block all detected threats | Production with sensitive data |
| `balanced` | Warn on low-severity, block on high-severity | Default; good for most deployments |
| `audit` | Warn on ordinary findings when paired with `enforce: false` | Initial rollout, testing |

For an observation trial, set `mode: audit` together with `enforce: false` (in `pipelock.example.yaml`, or `pipelock.extraConfig` in Helm). `mode: audit` alone keeps `enforce: true`, so ordinary findings still block. Even with `enforce: false`, core credential, SSRF and fail-closed transport checks can still block. Review the logs, then switch to `balanced` or `strict` and set `enforce: true` again (or remove the `enforce: false` line). Changing only the mode leaves `enforce: false` in place, so ordinary findings still won't block.

## Limitations

- Proxy variables are cooperative. Clients that don't honor them can connect directly unless the deployment enforces egress routing.
- The default examples don't configure TLS interception, so Pipelock can't scan encrypted HTTPS request or response bodies.
- Docker Compose has no egress network policies. The `/mcp` endpoint on port 3000 is still reachable directly (auth token required). For enforcement, use Kubernetes NetworkPolicies.
- Pipelock scans reverse-proxy bodies that declare media types, but it doesn't inspect secrets embedded inside a valid image.
- Signed receipts prove traffic that traversed Pipelock. They do not prove traffic could not bypass Pipelock; pair them with NetworkPolicies, containment, or firewall rules for non-bypass claims.

## Troubleshooting

### Pipelock container not starting

Check the config file is mounted correctly:
```bash
docker compose -f compose.ai.yml logs pipelock
```

Common issues:
- Missing `pipelock.example.yaml` file
- YAML syntax errors in config
- Port conflicts (8888 or 8889 already in use)
- `non-loopback MCP listener ... requires an auth token file`: Pipelock 3.2+ needs `--mcp-allow-unauthenticated` or `--mcp-auth-token-file`. See [MCP listener authentication](#mcp-listener-authentication).
- `has insecure permissions` or `permission denied` reading the listener token: see the file steps in [MCP listener authentication](#mcp-listener-authentication).

### LLM calls failing with proxy errors

If AI chat stops working after enabling Pipelock:
```bash
# Check Pipelock logs for blocked requests
docker compose -f compose.ai.yml logs pipelock --tail=50
```

If requests are being incorrectly blocked, switch to `audit` mode in the config file and restart:
```yaml
mode: audit
```

### MCP requests not reaching Sure

Verify the MCP upstream is configured correctly:
```bash
# Test from inside the Pipelock container
docker compose -f compose.ai.yml exec pipelock /pipelock healthcheck --addr 127.0.0.1:8888
```

Check that `MCP_API_TOKEN` and `MCP_USER_EMAIL` are set in your `.env` file and that the email matches an existing Sure user.

### Receipts are not being written

Run:

```bash
docker compose -f compose.ai.yml exec pipelock /pipelock keys status --config /etc/pipelock/pipelock.yaml
docker compose -f compose.ai.yml exec pipelock /pipelock doctor --config /etc/pipelock/pipelock.yaml
```

The `receipt-signing` key must be present, readable by the Pipelock process, and valid. The `flight_recorder.dir` path must be writable.
