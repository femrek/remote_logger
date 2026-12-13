//! Tier-3 End-to-End Test — full Docker Compose pipeline.
//!
//! This test exercises the entire log ingestion pipeline in one shot:
//!
//! ```text
//! [test] ──HTTP POST──► logger_gateway (8080)
//!                              │ JWT-authenticated proxy
//!                              ▼
//!                    validation_worker
//!                              │ rdkafka produce
//!                              ▼
//!                    Kafka broker (mobile-logs topic)
//!                              │ Fluent Bit consumes (Flush=2s)
//!                              ▼
//!                    OpenSearch (9200)  ◄── [test] asserts document exists
//! ```
//!
//! # Running
//! ```bash
//! # Default (Docker + native Flutter CLI):
//! cargo test --test e2e_test --manifest-path e2e/Cargo.toml -- --nocapture
//!
//! # Enable slim Docker fallback when Flutter is not installed on the host:
//! cargo test --test e2e_test --manifest-path e2e/Cargo.toml --features flutter-docker-fallback -- --nocapture
//!
//! # Skip only the Flutter plugin phase:
//! SKIP_FLUTTER_E2E=1 cargo test --test e2e_test --manifest-path e2e/Cargo.toml
//!
//! # Skip the entire E2E test without removing:
//! SKIP_E2E=1 cargo test --test e2e_test --manifest-path e2e/Cargo.toml
//! ```
//!
//! # Environment
//! Variables are loaded from `e2e/.env.test` at test start.
//! `GATEWAY_JWT_SECRET` is required; set it in `.env.test` before running.

use std::{
    collections::HashMap,
    path::Path,
    process::Command,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

const TEST_PRIVATE_KEY_PEM: &str = "-----BEGIN PRIVATE KEY-----\n\
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg/xzSZ8vFrWHzZjcl\n\
zdNiDxBcAFRguq8C6zYQ55IRjRehRANCAASUJHTKzY9L+qzNyS7xub7wknzA0sog\n\
5j5Vg2CEiQw2ZjYa1Wc4oCmcnqn6ruhdwE6qciYSDARvzdwN0w2nW8iq\n\
-----END PRIVATE KEY-----";

const TEST_PUBLIC_KEY_PEM: &str = "-----BEGIN PUBLIC KEY-----\n\
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAElCR0ys2PS/qszcku8bm+8JJ8wNLK\n\
IOY+VYNghIkMNmY2GtVnOKApnJ6p+q7oXcBOqnImEgwEb83cDdMNp1vIqg==\n\
-----END PUBLIC KEY-----";

// ─── DockerComposeHandle — RAII stack lifecycle ────────────────────────────────

/// Brings the compose stack up on construction and tears it down (volumes
/// included) when dropped — even if the test panics.
struct DockerComposeHandle {
    compose_files: Vec<String>,
}

impl DockerComposeHandle {
    /// Run `docker compose -f <file1> -f <file2> ... up -d --wait` with the supplied
    /// environment variables injected into the child process.
    ///
    /// `--wait` (Docker Compose v2) blocks until every service with a
    /// `healthcheck` reports healthy, removing the need for custom polling.
    fn up(compose_files: &[String], env_vars: &[(&str, &str)]) -> Self {
        eprintln!("[e2e] docker compose up -d --wait …");
        let mut cmd = Command::new("docker");
        cmd.arg("compose");
        for file in compose_files {
            cmd.args(["-f", file]);
        }
        cmd.args(["up", "--build", "-d", "--wait"]);
        for (k, v) in env_vars {
            cmd.env(k, v);
        }
        let status = cmd
            .status()
            .expect("Failed to invoke 'docker compose up' — is Docker running?");
        assert!(
            status.success(),
            "docker compose up exited with non-zero status: {status}"
        );
        Self {
            compose_files: compose_files.to_vec(),
        }
    }
}

impl Drop for DockerComposeHandle {
    fn drop(&mut self) {
        eprintln!("[e2e] Fetching docker compose logs …");
        let mut logs_cmd = Command::new("docker");
        logs_cmd.arg("compose");
        for file in &self.compose_files {
            logs_cmd.args(["-f", file]);
        }
        logs_cmd.arg("logs");
        if let Ok(mut child) = logs_cmd.spawn() {
            let _ = child.wait();
        }

        eprintln!("[e2e] docker compose down -v (teardown) …");
        let mut cmd = Command::new("docker");
        cmd.arg("compose");
        for file in &self.compose_files {
            cmd.args(["-f", file]);
        }
        cmd.args([
            "down",
            "-v",               // Remove named volumes (clean OpenSearch data).
            "--remove-orphans",
        ]);
        let status = cmd.status();
        match status {
            Ok(s) if s.success() => eprintln!("[e2e] Teardown succeeded"),
            Ok(s) => eprintln!("[e2e] WARNING: docker compose down exited with {s}"),
            Err(e) => eprintln!("[e2e] WARNING: docker compose down failed: {e}"),
        }
    }
}

// ─── Utilities ────────────────────────────────────────────────────────────────

/// Load env vars from `path` into the current process environment.
/// Missing file is logged but not fatal — caller can provide vars via the shell.
fn load_env_file(path: &str) {
    match dotenvy::from_filename(path) {
        Ok(_) => eprintln!("[e2e] Loaded env from {path}"),
        Err(e) => eprintln!("[e2e] Could not load env file '{path}': {e}"),
    }
}

/// Synchronously poll a TCP port until it accepts connections or until
/// `timeout` elapses. Returns `true` on success.
fn wait_for_port(host: &str, port: u16, timeout: Duration) -> bool {
    let addr = format!("{host}:{port}");
    let start = Instant::now();
    while start.elapsed() < timeout {
        if std::net::TcpStream::connect(&addr).is_ok() {
            eprintln!("[e2e] Port {addr} is ready");
            return true;
        }
        std::thread::sleep(Duration::from_secs(2));
    }
    eprintln!("[e2e] Timed out waiting for {addr}");
    false
}

/// Milliseconds since the Unix epoch — used to make the log message unique
/// so that a stale document from a previous failed run is never a false positive.
fn epoch_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis()
}

fn has_native_flutter() -> bool {
    Command::new("flutter")
        .arg("--version")
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
}

fn parse_flutter_e2e_report(stdout: &str) -> serde_json::Value {
    const PREFIX: &str = "E2E_REPORT_JSON=";
    for line in stdout.lines() {
        if let Some(idx) = line.find(PREFIX) {
            let json_str = line[idx + PREFIX.len()..].trim();
            return serde_json::from_str(json_str).unwrap_or_else(|e| {
                panic!("Failed to parse E2E_REPORT_JSON payload '{json_str}': {e}")
            });
        }
    }
    panic!(
        "Flutter E2E test succeeded but did not emit '{PREFIX}...' in stdout.\nFull stdout:\n{stdout}"
    );
}

fn run_flutter_e2e_native(
    project_root: &Path,
    gateway_url: &str,
    channel: &str,
    marker_prefix: &str,
) -> serde_json::Value {
    let flutter_pkg_dir = project_root.join("mobile").join("flutter_remote_logging");
    eprintln!(
        "[e2e] Running flutter_remote_logging E2E test natively in {:?} …",
        flutter_pkg_dir
    );

    let output = Command::new("flutter")
        .args([
            "test",
            "test/e2e/flutter_remote_logging_e2e_test.dart",
            "--reporter",
            "expanded",
        ])
        .current_dir(&flutter_pkg_dir)
        .env("E2E_GATEWAY_URL", gateway_url)
        .env("E2E_CHANNEL_ID", channel)
        .env("E2E_MARKER_PREFIX", marker_prefix)
        .output()
        .expect("Failed to spawn 'flutter test'");

    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    eprintln!("[e2e] flutter test stdout:\n{stdout}");
    if !stderr.is_empty() {
        eprintln!("[e2e] flutter test stderr:\n{stderr}");
    }

    assert!(
        output.status.success(),
        "Native flutter E2E test failed with status {}",
        output.status
    );

    parse_flutter_e2e_report(&stdout)
}

#[cfg(feature = "flutter-docker-fallback")]
fn resolve_compose_network(compose_files: &[String]) -> String {
    let mut ps_cmd = Command::new("docker");
    ps_cmd.arg("compose");
    for file in compose_files {
        ps_cmd.args(["-f", file]);
    }
    ps_cmd.args(["ps", "-q", "logger_gateway"]);

    if let Ok(ps_out) = ps_cmd.output() {
        let cid = String::from_utf8_lossy(&ps_out.stdout).trim().to_string();
        if !cid.is_empty() {
            if let Ok(inspect_out) = Command::new("docker")
                .args([
                    "inspect",
                    "-f",
                    "{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}",
                    &cid,
                ])
                .output()
            {
                let net = String::from_utf8_lossy(&inspect_out.stdout)
                    .trim()
                    .to_string();
                if !net.is_empty() {
                    return net;
                }
            }
        }
    }

    "docker_logger_network".to_string()
}

#[cfg(feature = "flutter-docker-fallback")]
fn run_flutter_e2e_docker(
    project_root: &Path,
    compose_files: &[String],
    channel: &str,
    marker_prefix: &str,
) -> serde_json::Value {
    const IMAGE_TAG: &str = "remote-logger-flutter-e2e:latest";
    let dockerfile = project_root.join("e2e").join("Dockerfile.flutter");
    eprintln!(
        "[e2e] Building slim Flutter E2E Docker image from {:?} …",
        dockerfile
    );

    let build_status = Command::new("docker")
        .args([
            "build",
            "-f",
            dockerfile.to_str().unwrap(),
            "-t",
            IMAGE_TAG,
            project_root.to_str().unwrap(),
        ])
        .status()
        .expect("Failed to invoke 'docker build' for Flutter E2E image");
    assert!(
        build_status.success(),
        "docker build for Flutter E2E image failed with status {build_status}"
    );

    let network = resolve_compose_network(compose_files);
    eprintln!(
        "[e2e] Running Flutter E2E container on network '{network}' against http://logger_gateway:8080 …"
    );

    let output = Command::new("docker")
        .args([
            "run",
            "--rm",
            "--network",
            &network,
            "-e",
            "E2E_GATEWAY_URL=http://logger_gateway:8080",
            "-e",
            &format!("E2E_CHANNEL_ID={channel}"),
            "-e",
            &format!("E2E_MARKER_PREFIX={marker_prefix}"),
            IMAGE_TAG,
        ])
        .output()
        .expect("Failed to invoke 'docker run' for Flutter E2E container");

    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    eprintln!("[e2e] docker flutter test stdout:\n{stdout}");
    if !stderr.is_empty() {
        eprintln!("[e2e] docker flutter test stderr:\n{stderr}");
    }

    assert!(
        output.status.success(),
        "Docker Flutter E2E test failed with status {}",
        output.status
    );

    parse_flutter_e2e_report(&stdout)
}

#[allow(unused_variables)]
fn run_flutter_e2e_client(
    project_root: &Path,
    compose_files: &[String],
    gateway_url: &str,
    channel: &str,
    marker_prefix: &str,
) -> serde_json::Value {
    let force_docker = std::env::var("E2E_FLUTTER_DOCKER")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false);

    #[cfg(feature = "flutter-docker-fallback")]
    {
        if force_docker || !has_native_flutter() {
            return run_flutter_e2e_docker(project_root, compose_files, channel, marker_prefix);
        }
        return run_flutter_e2e_native(project_root, gateway_url, channel, marker_prefix);
    }

    #[cfg(not(feature = "flutter-docker-fallback"))]
    {
        assert!(
            !force_docker,
            "E2E_FLUTTER_DOCKER is set, but Cargo feature 'flutter-docker-fallback' is not enabled. \
             Re-run with: cargo test --test e2e_test --manifest-path e2e/Cargo.toml --features flutter-docker-fallback"
        );
        assert!(
            has_native_flutter(),
            "Flutter CLI was not found in PATH. Install Flutter, enable '--features flutter-docker-fallback', \
             or set SKIP_FLUTTER_E2E=1 to skip the Flutter plugin E2E check."
        );
        run_flutter_e2e_native(project_root, gateway_url, channel, marker_prefix)
    }
}

fn query_opensearch_flutter_logs(
    opensearch_url: &str,
    opensearch_auth: &str,
    marker_prefix: &str,
) -> Option<serde_json::Value> {
    let url = format!("{opensearch_url}/mobile-logs-*/_search");
    let query_body = serde_json::json!({
        "size": 200,
        "query": {
            "match_phrase_prefix": {
                "message": marker_prefix
            }
        }
    });
    ureq::post(&url)
        .set("Authorization", opensearch_auth)
        .send_json(query_body)
        .ok()
        .and_then(|resp| resp.into_json::<serde_json::Value>().ok())
}

// ─── E2E test ─────────────────────────────────────────────────────────────────

/// Full pipeline test: gateway → worker → Kafka → Fluent Bit → OpenSearch.
///
/// The test is **enabled by default** and can be disabled by setting
/// `SKIP_E2E=1` (or `SKIP_E2E=true`) in the environment or in `e2e/.env.test`.
#[test]
fn e2e_full_pipeline_log_reaches_opensearch() {
    // ── 0. Load .env.test and check opt-out flag ──────────────────────────────
    let manifest_dir = env!("CARGO_MANIFEST_DIR"); // …/remote_logger_backend/e2e
    let env_file = format!("{manifest_dir}/.env.test");
    load_env_file(&env_file);

    if std::env::var("SKIP_E2E")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false)
    {
        eprintln!("[e2e] SKIP_E2E is set — skipping E2E test");
        return;
    }

    let jwt_private_key = std::env::var("GATEWAY_PRIVATE_KEY")
        .unwrap_or_else(|_| TEST_PRIVATE_KEY_PEM.to_string());
    let jwt_public_key = std::env::var("GATEWAY_PUBLIC_KEY")
        .unwrap_or_else(|_| TEST_PUBLIC_KEY_PEM.to_string());

    let admin_token = std::env::var("GATEWAY_ADMIN_TOKEN")
        .unwrap_or_else(|_| "admin-secret-token".to_string());

    let gateway_url = std::env::var("GATEWAY_URL")
        .unwrap_or_else(|_| "http://localhost:8080".to_string());

    let opensearch_url = std::env::var("OPENSEARCH_URL")
        .unwrap_or_else(|_| "http://localhost:9200".to_string());

    use base64::Engine as _;
    let opensearch_auth = format!(
        "Basic {}",
        base64::engine::general_purpose::STANDARD.encode("admin:Ax2ZlVoT4nH2FANX")
    );

    let channel = std::env::var("LOG_CHANNEL")
        .unwrap_or_else(|_| "example-app-dev".to_string());

    // ── 1. Resolve paths ──────────────────────────────────────────────────────
    //
    // CARGO_MANIFEST_DIR for this crate = …/remote_logger_backend/e2e
    // The compose file lives one directory up, under docker/.
    let project_root = Path::new(manifest_dir)
        .parent()
        .expect("CARGO_MANIFEST_DIR has no parent directory");

    let docker_dir = project_root.join("docker");
    
    let mut compose_file = docker_dir.join("docker-compose.yaml");
    if !compose_file.exists() {
        compose_file = docker_dir.join("docker-compose.yml");
    }

    let mut compose_dev_file = docker_dir.join("docker-compose-dev.yaml");
    if !compose_dev_file.exists() {
        compose_dev_file = docker_dir.join("docker-compose.dev.yaml");
    }

    assert!(
        compose_file.exists(),
        "docker-compose.yaml not found at {:?}",
        docker_dir
    );

    let mut compose_files = vec![compose_file.to_str().unwrap().to_string()];
    if compose_dev_file.exists() {
        compose_files.push(compose_dev_file.to_str().unwrap().to_string());
    }

    let keys_dir = docker_dir.join("keys");
    std::fs::create_dir_all(&keys_dir).expect("Failed to create keys directory");
    std::fs::write(keys_dir.join("private.pem"), &jwt_private_key).expect("Failed to write private.pem");
    std::fs::write(keys_dir.join("public.pem"), &jwt_public_key).expect("Failed to write public.pem");

    // ── 2. Bring up the compose stack ────────────────────────────────────────
    //
    // The `_stack` binding is intentionally held for the lifetime of this test.
    // When it goes out of scope (whether by return, panic, or normal exit) the
    // Drop impl runs `docker compose down -v` for guaranteed cleanup.
    let _stack = DockerComposeHandle::up(
        &compose_files,
        &[
            ("GATEWAY_ADMIN_TOKEN", &admin_token),
            ("OPENSEARCH_ADMIN_PASSWORD", "Ax2ZlVoT4nH2FANX"),
        ],
    );

    // ── 2.5. Seed Consul KV configuration ────────────────────────────────────
    eprintln!("[e2e] Waiting for Consul on port 8500 …");
    assert!(
        wait_for_port("localhost", 8500, Duration::from_secs(120)),
        "Consul did not become reachable within 120 s"
    );

    eprintln!("[e2e] Seeding Consul KV gateway config …");
    let consul_url = "http://localhost:8500";
    let global_config = serde_json::json!({
        "jwt": {
            "public_key_env": "GATEWAY_PUBLIC_KEY",
            "issuer": "logger-gateway",
            "ttl_seconds": 900
        },
        "max_body_bytes": 2097152
    });
    let channel_config = serde_json::json!({
        "id": "example-app-dev",
        "app_id": "dev.femrek.exampleapp.dev",
        "android_attestation_mode": "off",
        "ios_attestation_mode": "off"
    });

    ureq::put(&format!("{consul_url}/v1/kv/gateway/config/global"))
        .send_json(global_config)
        .expect("Failed to seed global config in Consul");

    ureq::put(&format!("{consul_url}/v1/kv/gateway/config/channels/example-app-dev"))
        .send_json(channel_config)
        .expect("Failed to seed channel config in Consul");

    // ── 3. Wait for dependent services ───────────────────────────────────────
    eprintln!("[e2e] Waiting for gateway on port 8080 …");
    assert!(
        wait_for_port("localhost", 8080, Duration::from_secs(300)),
        "Gateway did not become reachable within 300 s"
    );

    // Extra grace period: the gateway might reject connections while it reads
    // the workers.txt file and the validation worker replicas register.
    std::thread::sleep(Duration::from_secs(5));

    eprintln!("[e2e] Waiting for OpenSearch on port 9200 …");
    assert!(
        wait_for_port("localhost", 9200, Duration::from_secs(300)),
        "OpenSearch did not become reachable within 300 s"
    );

    // OpenSearch might accept TCP connections via docker-proxy before the HTTP API is actually ready.
    // Poll the root endpoint until it returns a successful status.
    let opensearch_api_start = Instant::now();
    let mut opensearch_ready = false;
    let mut last_err_msg = String::new();
    while opensearch_api_start.elapsed() < Duration::from_secs(300) {
        match ureq::get(&opensearch_url)
            .set("Authorization", &opensearch_auth)
            .call()
        {
            Ok(_) => {
                opensearch_ready = true;
                break;
            }
            Err(e) => {
                last_err_msg = format!("{:?}", e);
            }
        }
        std::thread::sleep(Duration::from_secs(2));
    }
    assert!(opensearch_ready, "OpenSearch HTTP API did not become ready in time. Last error: {}", last_err_msg);

    // ── 4. Obtain a gateway JWT via /auth/exchange ────────────────────────────
    //
    // Mirrors the pattern in scripts/send_logs.sh.
    eprintln!("[e2e] Exchanging attestation token for JWT …");
    let test_device_id = format!("e2e-device-{}", epoch_ms());
    let auth_body = serde_json::json!({
        "platform": "android",
        "attestation_token": "mock",
        "tenant_id": "example_tenant",
        "device_id": test_device_id,
        "device_metadata": {
            "timestamp": "2026-06-23T15:00:00Z",
            "deviceId": test_device_id,
            "sessionId": "session-123",
            "os": "Android",
            "osVersion": "13",
            "model": "Pixel 6",
            "brand": "Google",
            "device": "raven",
            "identifier": "build-1",
            "manufacturer": "Google",
            "isPhysicalDevice": "true"
        }
    });

    let auth_response: serde_json::Value = ureq::post(&format!("{gateway_url}/auth/exchange"))
        .set("Content-Type", "application/json")
        .set("X-Channel-Id", &channel)
        .send_json(auth_body)
        .expect("Auth exchange HTTP request failed")
        .into_json()
        .expect("Auth exchange response is not valid JSON");

    let jwt = auth_response["access_token"]
        .as_str()
        .expect("Auth exchange response missing 'access_token' field");

    eprintln!(
        "[e2e] JWT obtained (first 30 chars): {}…",
        &jwt[..jwt.len().min(30)]
    );

    // ── 5. POST a log with a unique message marker ────────────────────────────
    //
    // Route: /v1/logs/{channel} — the workaround path from spec report §1.
    let test_marker = format!("e2e-test-marker-{}", epoch_ms());
    eprintln!("[e2e] Sending log with unique marker: {test_marker}");
    let client_entry_device_id = format!("client-dev-{}", epoch_ms());
    let client_entry_session_id = format!("client-sess-{}", epoch_ms());

    let log_body = serde_json::json!({
        "timestamp":  "2026-06-23T15:00:00Z",
        "loggerName": "E2ETestLogger",
        "message":    test_marker,
        "level":      "INFO",
        "zone":       "main",
        "deviceId":   client_entry_device_id,
        "sessionId":  client_entry_session_id
    });

    let log_response = match ureq::post(&format!("{gateway_url}/v1/logs/{channel}"))
        .set("Content-Type", "application/json")
        .set("Authorization", &format!("Bearer {jwt}"))
        .send_json(log_body)
    {
        Ok(resp) => resp,
        Err(ureq::Error::Status(code, resp)) => {
            let body = resp.into_string().unwrap_or_default();
            panic!("Log POST HTTP request failed with code {code}. Response body: {body}");
        }
        Err(e) => panic!("Log POST HTTP request failed: {e:?}"),
    };

    assert_eq!(
        log_response.status(),
        200,
        "Expected 200 OK from gateway log endpoint, got {}",
        log_response.status()
    );
    eprintln!("[e2e] Gateway accepted the log → 200 OK ✓");

    // ── 6. Wait for Fluent Bit to flush ──────────────────────────────────────
    //
    // fluent-bit.conf sets `Flush 2` (2-second interval). We wait 5 seconds to
    // allow for the full flush cycle plus OpenSearch indexing latency.
    eprintln!("[e2e] Waiting 5 s for Fluent Bit flush (Flush=2) + indexing …");
    std::thread::sleep(Duration::from_secs(5));

    // ── 7. Query OpenSearch for the test marker in mobile-logs-* ──────────────
    //
    // The index name is `mobile-logs-{app_id}` plus Fluent Bit's date suffix
    // (Logstash_Format=On), e.g. `mobile-logs-dev.femrek.exampleapp.dev-2026.06.24`.
    // The wildcard pattern covers all date suffixes.
    let search_url = format!(
        "{opensearch_url}/mobile-logs-*/_search?q=message:{}",
        test_marker
    );
    eprintln!("[e2e] Querying OpenSearch: {search_url}");

    let mut search_response = serde_json::Value::Null;
    let mut total_hits = 0;
    let search_start = Instant::now();

    while search_start.elapsed() < Duration::from_secs(30) {
        if let Ok(resp) = ureq::get(&search_url)
            .set("Authorization", &opensearch_auth)
            .call()
        {
            if let Ok(json) = resp.into_json::<serde_json::Value>() {
                search_response = json;
                total_hits = search_response["hits"]["total"]["value"].as_u64().unwrap_or(0);
                if total_hits > 0 {
                    break;
                }
            }
        }
        std::thread::sleep(Duration::from_secs(2));
    }

    eprintln!(
        "[e2e] OpenSearch response (hits.total): {}",
        search_response["hits"]["total"]
    );

    // ── 8. Assert document was indexed into mobile-logs-* ─────────────────────
    assert!(
        total_hits > 0,
        "Expected at least 1 document in OpenSearch with message '{}', but got 0 hits.\n\
         Full search response:\n{search_response:#}",
        test_marker
    );

    let log_hit_source = &search_response["hits"]["hits"][0]["_source"];
    assert_eq!(
        log_hit_source["deviceId"], client_entry_device_id,
        "deviceId in log must be kept from client log entry"
    );
    assert_eq!(
        log_hit_source["sessionId"], client_entry_session_id,
        "sessionId in log must be kept from client log entry"
    );
    assert_eq!(
        log_hit_source["deviceIdJwt"], test_device_id,
        "deviceIdJwt in log must be stamped from JWT claims"
    );
    assert!(
        log_hit_source["sessionIdJwt"].is_string() && !log_hit_source["sessionIdJwt"].as_str().unwrap().is_empty(),
        "sessionIdJwt in log must be stamped from JWT claims"
    );

    eprintln!("[e2e] ✓ Found {total_hits} document(s) in mobile-logs-* with kept log entry fields and stamped JWT fields!");

    // ── 9. Query OpenSearch for the device metadata in mobile-devices-* ───────
    let device_search_url = format!(
        "{opensearch_url}/mobile-devices-*/_search?q=device_id:{}",
        test_device_id
    );
    eprintln!("[e2e] Querying OpenSearch for device metadata: {device_search_url}");

    let mut device_search_response = serde_json::Value::Null;
    let mut device_total_hits = 0;
    let device_search_start = Instant::now();

    while device_search_start.elapsed() < Duration::from_secs(30) {
        if let Ok(resp) = ureq::get(&device_search_url)
            .set("Authorization", &opensearch_auth)
            .call()
        {
            if let Ok(json) = resp.into_json::<serde_json::Value>() {
                device_search_response = json;
                device_total_hits = device_search_response["hits"]["total"]["value"]
                    .as_u64()
                    .unwrap_or(0);
                if device_total_hits > 0 {
                    break;
                }
            }
        }
        std::thread::sleep(Duration::from_secs(2));
    }

    eprintln!(
        "[e2e] OpenSearch device metadata response (hits.total): {}",
        device_search_response["hits"]["total"]
    );

    // ── 10. Assert device metadata was indexed into mobile-devices-* ──────────
    assert!(
        device_total_hits > 0,
        "Expected at least 1 document in OpenSearch in mobile-devices-* with device_id '{}', but got 0 hits.\n\
         Full search response:\n{device_search_response:#}",
        test_device_id
    );

    let hit_source = &device_search_response["hits"]["hits"][0]["_source"];
    assert_eq!(hit_source["event_type"], "system_startup", "event_type must be system_startup");
    assert_eq!(hit_source["log_index_prefix"], "mobile-devices-dev.femrek.exampleapp.dev", "log_index_prefix must match");
    assert_eq!(hit_source["device_id"], test_device_id, "device_id must match");
    assert_eq!(hit_source["metadata"]["os"], "Android", "metadata.os must match");
    assert_eq!(hit_source["metadata"]["model"], "Pixel 6", "metadata.model must match");

    eprintln!("[e2e] ✓ Found {device_total_hits} device document(s) in mobile-devices-* — direct HTTP E2E checks passed!");

    // ── 11. Run flutter_remote_logging E2E test ───────────────────────────────
    if std::env::var("SKIP_FLUTTER_E2E")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false)
    {
        eprintln!("[e2e] SKIP_FLUTTER_E2E is set — skipping Flutter plugin E2E checks");
        return;
    }

    let flutter_marker_prefix = format!("flutter-e2e-{}", epoch_ms());
    let flutter_report = run_flutter_e2e_client(
        project_root,
        &compose_files,
        &gateway_url,
        &channel,
        &flutter_marker_prefix,
    );

    let flutter_device_id = flutter_report["device_id"]
        .as_str()
        .expect("Flutter E2E report missing 'device_id'")
        .to_string();
    let expected_logs_json = flutter_report["expected_logs"]
        .as_array()
        .expect("Flutter E2E report missing 'expected_logs' array");
    assert!(
        !expected_logs_json.is_empty(),
        "Flutter E2E report 'expected_logs' must not be empty"
    );

    let mut expected_by_message: HashMap<String, (String, String, String)> = HashMap::new();
    let mut expected_order: Vec<String> = Vec::with_capacity(expected_logs_json.len());
    for entry in expected_logs_json {
        let scenario = entry["scenario"]
            .as_str()
            .unwrap_or("unspecified")
            .to_string();
        let msg = entry["message"]
            .as_str()
            .expect("expected_logs item missing 'message'")
            .to_string();
        let level = entry["level"]
            .as_str()
            .expect("expected_logs item missing 'level'")
            .to_string();
        let logger_name = entry["logger_name"]
            .as_str()
            .expect("expected_logs item missing 'logger_name'")
            .to_string();
        expected_order.push(msg.clone());
        expected_by_message.insert(msg, (scenario, level, logger_name));
    }
    let expected_count = expected_by_message.len();

    // ── 12. Verify exact delivery and zero duplicates in mobile-logs-* ────────
    eprintln!(
        "[e2e] Polling OpenSearch for {expected_count} Flutter plugin logs (prefix: {flutter_marker_prefix}) …"
    );

    let mut flutter_search_response = serde_json::Value::Null;
    let mut flutter_total_hits = 0u64;
    let flutter_search_start = Instant::now();

    while flutter_search_start.elapsed() < Duration::from_secs(30) {
        if let Some(json) = query_opensearch_flutter_logs(
            &opensearch_url,
            &opensearch_auth,
            &flutter_marker_prefix,
        ) {
            flutter_total_hits = json["hits"]["total"]["value"].as_u64().unwrap_or(0);
            flutter_search_response = json;
            if flutter_total_hits >= expected_count as u64 {
                break;
            }
        }
        std::thread::sleep(Duration::from_secs(2));
    }

    // Settle window (> 2x Fluent Bit's 2s Flush interval) to catch any late-arriving duplicates.
    eprintln!("[e2e] Waiting 6 s settle window to ensure no duplicate logs are flushed …");
    std::thread::sleep(Duration::from_secs(6));

    if let Some(json) = query_opensearch_flutter_logs(
        &opensearch_url,
        &opensearch_auth,
        &flutter_marker_prefix,
    ) {
        flutter_total_hits = json["hits"]["total"]["value"].as_u64().unwrap_or(0);
        flutter_search_response = json;
    }

    let hits = flutter_search_response["hits"]["hits"]
        .as_array()
        .expect("OpenSearch response missing hits.hits array");
    let mut seen_counts: HashMap<String, usize> = HashMap::new();
    let mut unexpected_messages: Vec<String> = Vec::new();

    for hit in hits {
        let src = &hit["_source"];
        let msg = src["message"]
            .as_str()
            .expect("Indexed Flutter log missing 'message'")
            .to_string();
        *seen_counts.entry(msg.clone()).or_insert(0) += 1;

        let Some((scenario, expected_level, expected_logger_name)) = expected_by_message.get(&msg)
        else {
            unexpected_messages.push(msg);
            continue;
        };

        assert_eq!(
            src["level"].as_str(),
            Some(expected_level.as_str()),
            "[scenario={scenario}] Log level mismatch for message '{msg}'"
        );
        assert_eq!(
            src["loggerName"].as_str(),
            Some(expected_logger_name.as_str()),
            "[scenario={scenario}] loggerName mismatch for message '{msg}'"
        );
        assert_eq!(
            src["deviceIdJwt"].as_str(),
            Some(flutter_device_id.as_str()),
            "[scenario={scenario}] deviceIdJwt mismatch for message '{msg}'"
        );
        assert!(
            src["sessionId"]
                .as_str()
                .map(|s| !s.is_empty())
                .unwrap_or(false),
            "[scenario={scenario}] sessionId must be non-empty for message '{msg}'"
        );
        assert!(
            src["sessionIdJwt"]
                .as_str()
                .map(|s| !s.is_empty())
                .unwrap_or(false),
            "[scenario={scenario}] sessionIdJwt must be non-empty for message '{msg}'"
        );
    }

    let mut count_mismatches: Vec<String> = Vec::new();
    for expected_msg in &expected_order {
        let count = seen_counts.get(expected_msg).copied().unwrap_or(0);
        if count != 1 {
            let (scenario, _, _) = &expected_by_message[expected_msg];
            count_mismatches.push(format!(
                "  - [scenario={scenario}] '{expected_msg}': expected 1, found {count}"
            ));
        }
    }

    assert!(
        unexpected_messages.is_empty()
            && count_mismatches.is_empty()
            && flutter_total_hits == expected_count as u64,
        "Flutter plugin E2E log count/duplication check failed \
         (total_hits={flutter_total_hits}, expected={expected_count}).\n\
         Mismatches:\n{}\n\
         Unexpected messages: {:?}\n\
         Full search response:\n{flutter_search_response:#}",
        if count_mismatches.is_empty() {
            "  (none)".to_string()
        } else {
            count_mismatches.join("\n")
        },
        unexpected_messages,
    );

    eprintln!(
        "[e2e] ✓ All {expected_count} Flutter plugin logs delivered to mobile-logs-* with zero duplicates!"
    );

    // ── 13. Verify Flutter plugin device metadata in mobile-devices-* ─────────
    let flutter_device_search_url = format!(
        "{opensearch_url}/mobile-devices-*/_search?q=device_id:{}",
        flutter_device_id
    );
    eprintln!(
        "[e2e] Querying OpenSearch for Flutter device metadata: {flutter_device_search_url}"
    );

    let mut flutter_device_response = serde_json::Value::Null;
    let mut flutter_device_hits = 0u64;
    let flutter_device_start = Instant::now();

    while flutter_device_start.elapsed() < Duration::from_secs(30) {
        if let Ok(resp) = ureq::get(&flutter_device_search_url)
            .set("Authorization", &opensearch_auth)
            .call()
        {
            if let Ok(json) = resp.into_json::<serde_json::Value>() {
                flutter_device_response = json;
                flutter_device_hits = flutter_device_response["hits"]["total"]["value"]
                    .as_u64()
                    .unwrap_or(0);
                if flutter_device_hits > 0 {
                    break;
                }
            }
        }
        std::thread::sleep(Duration::from_secs(2));
    }

    assert!(
        flutter_device_hits > 0,
        "Expected at least 1 Flutter device document in mobile-devices-* with device_id '{flutter_device_id}', \
         but got 0 hits.\nFull response:\n{flutter_device_response:#}"
    );

    let flutter_device_src = &flutter_device_response["hits"]["hits"][0]["_source"];
    assert_eq!(
        flutter_device_src["event_type"], "system_startup",
        "Flutter device event_type must be system_startup"
    );
    assert_eq!(
        flutter_device_src["log_index_prefix"], "mobile-devices-dev.femrek.exampleapp.dev",
        "Flutter device log_index_prefix must match"
    );
    assert_eq!(
        flutter_device_src["device_id"], flutter_device_id,
        "Flutter device_id must match"
    );
    assert_eq!(
        flutter_device_src["metadata"]["identifier"], "dev.femrek.exampleapp.dev",
        "Flutter device metadata.identifier must match"
    );

    eprintln!(
        "[e2e] ✓ Found {flutter_device_hits} Flutter device document(s) in mobile-devices-* — full E2E test passed!"
    );

    // `_stack` is dropped here → `docker compose down -v` runs automatically.
}
