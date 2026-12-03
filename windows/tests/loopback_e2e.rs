#![deny(unused_must_use)]

use std::fs;
use std::path::PathBuf;
use std::time::Duration;

use btscreen_win_agent::crypto::{sha256_hex, PairedHostStore};
use btscreen_win_agent::input_inject::InputInjector;
use btscreen_win_agent::protocol::{
    ConsumerReport, KeyboardReport, PointerHighResReport, PointerReport, HID_BTN_LEFT,
    HID_MOD_LEFT_SHIFT,
};
use btscreen_win_agent::session::{
    run_client_session, start_mock_mac_hub, AgentConfig, MockMacHubConfig,
};
use uuid::Uuid;

#[derive(Default)]
struct RecordingInjector {
    keyboards: Vec<KeyboardReport>,
    pointers: Vec<PointerReport>,
    pointers_hi_res: Vec<PointerHighResReport>,
    consumers: Vec<ConsumerReport>,
    warps: Vec<(i32, i32)>,
    release_all_calls: usize,
}

impl InputInjector for RecordingInjector {
    fn apply_keyboard(&mut self, report: &KeyboardReport) {
        self.keyboards.push(*report);
    }

    fn apply_pointer(&mut self, report: &PointerReport) {
        self.pointers.push(*report);
    }

    fn apply_pointer_high_res(&mut self, report: &PointerHighResReport) {
        self.pointers_hi_res.push(*report);
    }

    fn apply_consumer(&mut self, report: &ConsumerReport) {
        self.consumers.push(*report);
    }

    fn warp_cursor(&mut self, x: i32, y: i32) {
        self.warps.push((x, y));
    }

    fn release_all(&mut self) {
        self.release_all_calls += 1;
    }
}

fn make_temp_dir(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("btscreen_e2e_{label}_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir).expect("create temp dir");
    dir
}

#[test]
fn test_loopback_pair_and_ltk_reconnect_e2e() {
    let temp_root = make_temp_dir("pair_and_ltk");
    let download_dir = temp_root.join("downloads");
    let store_path = temp_root.join("paired_hosts.json");
    fs::create_dir_all(&download_dir).unwrap();

    let payload = b"btScreen Windows <-> macOS loopback E2E verified payload\n".repeat(48);
    let expected_sha = sha256_hex(&payload);

    let hub = start_mock_mac_hub(MockMacHubConfig {
        bind_addr: "127.0.0.1:0".to_string(),
        pairing_code: "482913".to_string(),
        max_connections: Some(2),
        run_scripted_probe: true,
        sample_file_name: "e2e_transfer.dat".to_string(),
        sample_file_bytes: payload.clone(),
        corrupt_file_checksum: false,
        announce_mdns: false,
    })
    .expect("start MockMacHub");
    let port = hub.port();

    // Session 1: PairWithCode (with disk-backed PairedHostStore)
    let mut store = PairedHostStore::load_from(store_path.clone()).expect("init store");
    let mut injector = RecordingInjector::default();
    let cfg_pair = AgentConfig {
        host: "127.0.0.1".to_string(),
        port,
        pairing_code: Some("482913".to_string()),
        download_dir: download_dir.clone(),
        dry_run_input: true,
        enable_capture: false,
        ..AgentConfig::default()
    };

    let stats_pair = run_client_session(&cfg_pair, &mut store, &mut injector, None, None)
        .expect("Session 1 PairWithCode should succeed");

    assert_eq!(stats_pair.handshake_mode, "PairWithCode");
    assert!(stats_pair.ltk_persisted);
    assert_eq!(stats_pair.peer_name.as_deref(), Some("Mock-MacBook-Pro"));
    assert_eq!(stats_pair.peer_os.as_deref(), Some("macos"));
    assert_eq!(stats_pair.heartbeats_replied, 1);
    assert_eq!(stats_pair.enter_edge_events, 1);
    assert_eq!(stats_pair.keyboard_reports, 2);
    assert_eq!(stats_pair.pointer_reports, 2);
    assert_eq!(stats_pair.pointer_high_res_reports, 1);
    assert_eq!(stats_pair.consumer_reports, 2);
    assert_eq!(stats_pair.release_all_events, 1);
    assert_eq!(stats_pair.clipboard_tickets_received, 1);
    assert_eq!(stats_pair.files_received.len(), 1);
    assert_eq!(stats_pair.file_acks_sent, 1);

    // Verify injector observed every HID report accurately
    assert_eq!(injector.warps.len(), 1);
    assert_eq!(
        injector.keyboards[0],
        KeyboardReport::new(HID_MOD_LEFT_SHIFT, [0x04, 0, 0, 0, 0, 0])
    );
    assert_eq!(injector.keyboards[1], KeyboardReport::EMPTY);
    assert_eq!(injector.pointers[0].buttons, HID_BTN_LEFT);
    assert_eq!(injector.pointers[0].dx, 12);
    assert_eq!(injector.pointers[0].dy, -8);
    assert_eq!(injector.pointers_hi_res[0].dx, 320);
    assert_eq!(injector.pointers_hi_res[0].dy, -160);
    assert_eq!(injector.consumers[0].bitmask, ConsumerReport::VOLUME_UP);
    assert!(injector.release_all_calls >= 2); // explicit ReleaseAll frame + exit cleanup

    // Verify file contents & SHA-256 on disk
    let saved_bytes = fs::read(&stats_pair.files_received[0]).expect("read saved E2E file");
    assert_eq!(saved_bytes, payload);
    assert_eq!(sha256_hex(&saved_bytes), expected_sha);

    // Reload PairedHostStore from disk to verify LTK persistence across restarts
    let mut reloaded_store = PairedHostStore::load_from(store_path).expect("reload store");
    assert_eq!(reloaded_store.hosts().len(), 1);

    // Session 2: Zero-prompt ReconnectWithLTK (no pairing code!)
    let mut injector2 = RecordingInjector::default();
    let cfg_ltk = AgentConfig {
        host: "127.0.0.1".to_string(),
        port,
        pairing_code: None,
        download_dir: download_dir.clone(),
        dry_run_input: true,
        enable_capture: false,
        ..AgentConfig::default()
    };

    let stats_ltk = run_client_session(&cfg_ltk, &mut reloaded_store, &mut injector2, None, None)
        .expect("Session 2 ReconnectWithLTK should succeed");
    assert_eq!(stats_ltk.handshake_mode, "ReconnectWithLTK");
    assert!(!stats_ltk.ltk_persisted);
    assert_eq!(stats_ltk.heartbeats_replied, 1);
    assert_eq!(stats_ltk.files_received.len(), 1);

    let hub_reports = hub.join().expect("join MockMacHub");
    assert_eq!(hub_reports.len(), 2);
    assert_eq!(hub_reports[0].handshake_mode, "PairWithCode");
    assert_eq!(hub_reports[1].handshake_mode, "ReconnectWithLTK");
    for rep in &hub_reports {
        assert_eq!(rep.client_os, "windows");
        assert!(rep.heartbeat_rtt_ok);
        assert!(rep.clipboard_ack_ok);
        assert_eq!(rep.file_ack_status, Some(0));
    }

    let _ = fs::remove_dir_all(&temp_root);
}

#[test]
fn test_wrong_pairing_code_rejected_and_rate_limited() {
    let temp_dir = make_temp_dir("rate_limit");
    let hub = start_mock_mac_hub(MockMacHubConfig {
        bind_addr: "127.0.0.1:0".to_string(),
        pairing_code: "654321".to_string(),
        max_connections: None,
        run_scripted_probe: true,
        ..MockMacHubConfig::default()
    })
    .expect("start MockMacHub");
    let port = hub.port();

    let mut store = PairedHostStore::in_memory();
    let mut injector = RecordingInjector::default();

    // 5 failed attempts with wrong code should all fail and exhaust the rate limiter
    for attempt in 0..5 {
        let cfg = AgentConfig {
            host: "127.0.0.1".to_string(),
            port,
            pairing_code: Some("000000".to_string()),
            download_dir: temp_dir.clone(),
            dry_run_input: true,
            connect_timeout: Duration::from_secs(2),
            ..AgentConfig::default()
        };
        let res = run_client_session(&cfg, &mut store, &mut injector, None, None);
        assert!(res.is_err(), "wrong pairing code attempt {attempt} must fail");
    }

    // 6th attempt even with the CORRECT code must now be rejected with RateLimited
    let cfg_good = AgentConfig {
        host: "127.0.0.1".to_string(),
        port,
        pairing_code: Some("654321".to_string()),
        download_dir: temp_dir.clone(),
        dry_run_input: true,
        connect_timeout: Duration::from_secs(2),
        ..AgentConfig::default()
    };
    let err = run_client_session(&cfg_good, &mut store, &mut injector, None, None)
        .expect_err("6th attempt must be rate-limited");
    let err_chain = format!("{err:#}");
    assert!(
        err_chain.contains("RateLimited"),
        "expected RateLimited error, got: {err_chain}"
    );

    hub.stop();
    let reports = hub.join().expect("join rate-limited hub");
    assert!(reports.is_empty());
    let _ = fs::remove_dir_all(&temp_dir);
}

#[test]
fn test_file_transfer_checksum_mismatch_rejected() {
    let temp_dir = make_temp_dir("bad_sha");
    let hub = start_mock_mac_hub(MockMacHubConfig {
        bind_addr: "127.0.0.1:0".to_string(),
        pairing_code: "112233".to_string(),
        max_connections: Some(1),
        run_scripted_probe: true,
        sample_file_name: "corrupted.bin".to_string(),
        sample_file_bytes: b"checksum mismatch test payload bytes".to_vec(),
        corrupt_file_checksum: true,
        announce_mdns: false,
    })
    .expect("start MockMacHub");
    let port = hub.port();

    let mut store = PairedHostStore::in_memory();
    let mut injector = RecordingInjector::default();
    let cfg = AgentConfig {
        host: "127.0.0.1".to_string(),
        port,
        pairing_code: Some("112233".to_string()),
        download_dir: temp_dir.clone(),
        dry_run_input: true,
        ..AgentConfig::default()
    };

    let stats = run_client_session(&cfg, &mut store, &mut injector, None, None)
        .expect("session itself should stay alive and NACK bad file");
    assert!(
        stats.files_received.is_empty(),
        "corrupted file must not be accepted"
    );
    assert_eq!(stats.file_acks_sent, 1);

    let reports = hub.join().expect("join MockMacHub");
    assert_eq!(reports.len(), 1);
    assert_eq!(
        reports[0].file_ack_status,
        Some(2),
        "expected FileAck status=2 (checksum_mismatch)"
    );

    let _ = fs::remove_dir_all(&temp_dir);
}

#[test]
fn test_unknown_device_ltk_rejected() {
    let temp_dir = make_temp_dir("unknown_ltk");
    let hub = start_mock_mac_hub(MockMacHubConfig {
        bind_addr: "127.0.0.1:0".to_string(),
        pairing_code: "998877".to_string(),
        max_connections: None,
        run_scripted_probe: true,
        ..MockMacHubConfig::default()
    })
    .expect("start MockMacHub");
    let port = hub.port();

    let mut store = PairedHostStore::in_memory();
    store.upsert(
        hub.server_device_id(),
        "FakeHost".to_string(),
        "127.0.0.1".to_string(),
        port,
        [0xAA; 32],
    );
    let mut injector = RecordingInjector::default();

    let cfg = AgentConfig {
        host: "127.0.0.1".to_string(),
        port,
        pairing_code: None,
        download_dir: temp_dir.clone(),
        dry_run_input: true,
        ..AgentConfig::default()
    };

    let err = run_client_session(&cfg, &mut store, &mut injector, None, None)
        .expect_err("unknown device LTK reconnect must fail");
    let err_chain = format!("{err:#}");
    assert!(
        err_chain.contains("UnknownDevice"),
        "expected UnknownDevice rejection, got: {err_chain}"
    );

    hub.stop();
    let _ = hub.join();
    let _ = fs::remove_dir_all(&temp_dir);
}
