#![deny(unused_must_use)]

use std::io::Cursor;
use std::net::{IpAddr, Ipv4Addr};
use std::path::PathBuf;

use btscreen_win_agent::crypto::{
    compute_client_mac, compute_golden_crypto_vector, compute_server_mac,
    derive_pair_secret_from_code, derive_session_keys, hex_decode, hex_decode_exact, hex_encode,
    keypair_from_bytes, verify_mac_constant_time, EncryptedChannel,
};
use btscreen_win_agent::discovery::{
    build_ptr_query, build_service_announcement, is_service_ptr_query, parse_host_port,
    parse_mdns_response, BTSCREEN_SERVICE_TYPE,
};
use btscreen_win_agent::protocol::{
    read_record, write_record, ClientAuth, ClientHello, ClipboardPullRequestPayload,
    ClipboardTicketPayload, ConsumerReport, DeviceInfoPayload, DisplayDescriptor, FileOfferPayload,
    HandshakeMode, HandshakeStatus, KeyboardReport, PointerHighResReport, PointerReport,
    ScreenEdge, ServerHello, WireFrame, DEFAULT_LAN_PORT, MAX_RECORD_LEN, PROTOCOL_VERSION,
};
use btscreen_win_agent::scancode::{
    all_mappings, hid_to_scancode, scancode_to_hid, KeyTransition, KeyboardStateDiffer,
    WinScancode,
};

fn load_test_vectors() -> serde_json::Value {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let vectors_path = manifest_dir
        .parent()
        .expect("windows crate should live under repo root")
        .join("protocol")
        .join("test_vectors.json");
    let raw = std::fs::read_to_string(&vectors_path)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", vectors_path.display()));
    serde_json::from_str(&raw).expect("valid protocol/test_vectors.json")
}

#[test]
fn test_golden_binary_frames_from_json() {
    let doc = load_test_vectors();
    let frames = doc["binary_frames"]
        .as_array()
        .expect("binary_frames must be an array");
    assert!(
        frames.len() >= 15,
        "expected at least 15 binary frame vectors, got {}",
        frames.len()
    );

    for entry in frames {
        let name = entry["name"].as_str().expect("vector name");
        let frame_type = entry["frame_type"].as_u64().expect("frame_type") as u8;
        let wire_hex = entry["wire_hex"].as_str().expect("wire_hex");
        let fields = &entry["fields"];

        let expected_frame = match frame_type {
            0x01 => WireFrame::ClientHello(ClientHello {
                version: fields["version"].as_u64().unwrap() as u8,
                mode: HandshakeMode::from_u8(fields["mode"].as_u64().unwrap() as u8).unwrap(),
                client_ephemeral_pub: hex_decode_exact::<32>(
                    fields["client_ephemeral_pub_hex"].as_str().unwrap(),
                )
                .unwrap(),
                client_nonce: hex_decode_exact::<16>(fields["client_nonce_hex"].as_str().unwrap())
                    .unwrap(),
                client_device_id: hex_decode_exact::<16>(
                    fields["client_device_id_hex"].as_str().unwrap(),
                )
                .unwrap(),
            }),
            0x02 => WireFrame::ServerHello(ServerHello {
                version: fields["version"].as_u64().unwrap() as u8,
                status: HandshakeStatus::from_u8(fields["status"].as_u64().unwrap() as u8).unwrap(),
                server_ephemeral_pub: hex_decode_exact::<32>(
                    fields["server_ephemeral_pub_hex"].as_str().unwrap(),
                )
                .unwrap(),
                server_nonce: hex_decode_exact::<16>(fields["server_nonce_hex"].as_str().unwrap())
                    .unwrap(),
                server_device_id: hex_decode_exact::<16>(
                    fields["server_device_id_hex"].as_str().unwrap(),
                )
                .unwrap(),
                server_mac: hex_decode_exact::<32>(fields["server_mac_hex"].as_str().unwrap())
                    .unwrap(),
            }),
            0x03 => WireFrame::ClientAuth(ClientAuth {
                client_mac: hex_decode_exact::<32>(fields["client_mac_hex"].as_str().unwrap())
                    .unwrap(),
            }),
            0x11 => WireFrame::HeartbeatPing {
                timestamp_ms: fields["timestamp_ms"].as_u64().unwrap(),
            },
            0x12 => WireFrame::HeartbeatPong {
                timestamp_ms: fields["timestamp_ms"].as_u64().unwrap(),
            },
            0x13 => WireFrame::EnterEdge {
                edge: ScreenEdge::from_u8(fields["edge"].as_u64().unwrap() as u8).unwrap(),
                normalized_ratio: fields["normalized_ratio"].as_f64().unwrap() as f32,
                display_index: fields["display_index"].as_u64().unwrap() as u8,
            },
            0x14 => WireFrame::ReturnEdge {
                edge: ScreenEdge::from_u8(fields["edge"].as_u64().unwrap() as u8).unwrap(),
                normalized_ratio: fields["normalized_ratio"].as_f64().unwrap() as f32,
                display_index: fields["display_index"].as_u64().unwrap() as u8,
            },
            0x15 => WireFrame::ReleaseAll,
            0x20 => {
                let keys_json = fields["keys"].as_array().unwrap();
                let mut keys = [0u8; 6];
                for (i, v) in keys_json.iter().enumerate() {
                    keys[i] = v.as_u64().unwrap() as u8;
                }
                WireFrame::Keyboard(KeyboardReport {
                    modifiers: fields["modifiers"].as_u64().unwrap() as u8,
                    reserved: fields["reserved"].as_u64().unwrap() as u8,
                    keys,
                })
            }
            0x21 => WireFrame::Pointer(PointerReport {
                buttons: fields["buttons"].as_u64().unwrap() as u8,
                dx: fields["dx"].as_i64().unwrap() as i8,
                dy: fields["dy"].as_i64().unwrap() as i8,
                wheel_v: fields["wheel_v"].as_i64().unwrap() as i8,
                wheel_h: fields["wheel_h"].as_i64().unwrap() as i8,
            }),
            0x22 => WireFrame::PointerHighRes(PointerHighResReport {
                buttons: fields["buttons"].as_u64().unwrap() as u8,
                dx: fields["dx"].as_i64().unwrap() as i16,
                dy: fields["dy"].as_i64().unwrap() as i16,
                wheel_v: fields["wheel_v"].as_i64().unwrap() as i16,
                wheel_h: fields["wheel_h"].as_i64().unwrap() as i16,
                flags: fields["flags"].as_u64().unwrap() as u8,
            }),
            0x23 => WireFrame::Consumer(ConsumerReport {
                bitmask: fields["bitmask"].as_u64().unwrap() as u16,
            }),
            0x32 => WireFrame::ClipboardChunk {
                ticket_id: hex_decode_exact::<16>(fields["ticket_id_hex"].as_str().unwrap())
                    .unwrap(),
                seq: fields["seq"].as_u64().unwrap() as u32,
                is_final: fields["is_final"].as_bool().unwrap(),
                data: hex_decode(fields["data_hex"].as_str().unwrap()).unwrap(),
            },
            0x33 => WireFrame::ClipboardAck {
                ticket_id: hex_decode_exact::<16>(fields["ticket_id_hex"].as_str().unwrap())
                    .unwrap(),
                status: fields["status"].as_u64().unwrap() as u8,
            },
            0x35 => WireFrame::FileChunk {
                transfer_id: hex_decode_exact::<16>(fields["transfer_id_hex"].as_str().unwrap())
                    .unwrap(),
                seq: fields["seq"].as_u64().unwrap() as u32,
                is_final: fields["is_final"].as_bool().unwrap(),
                data: hex_decode(fields["data_hex"].as_str().unwrap()).unwrap(),
            },
            0x36 => WireFrame::FileAck {
                transfer_id: hex_decode_exact::<16>(fields["transfer_id_hex"].as_str().unwrap())
                    .unwrap(),
                status: fields["status"].as_u64().unwrap() as u8,
            },
            other => panic!("unhandled frame_type 0x{other:02x} in vector {name}"),
        };

        let encoded = expected_frame.encode();
        assert_eq!(
            hex_encode(&encoded),
            wire_hex,
            "encode mismatch for vector '{name}'"
        );

        let raw_bytes = hex_decode(wire_hex).unwrap();
        let decoded = WireFrame::decode(&raw_bytes)
            .unwrap_or_else(|e| panic!("decode failed for vector '{name}': {e}"));
        assert_eq!(
            decoded, expected_frame,
            "decode mismatch for vector '{name}'"
        );
    }
}

#[test]
fn test_record_framing_and_bounds() {
    let mut buf = Vec::new();
    let payload = b"\x15";
    write_record(&mut buf, payload).expect("write valid record");
    assert_eq!(&buf[..4], &[0, 0, 0, 1]);

    let mut cursor = Cursor::new(buf);
    let read_back = read_record(&mut cursor).expect("read valid record");
    assert_eq!(read_back, payload);

    // Empty body rejected on write
    let mut empty_out = Vec::new();
    assert!(write_record(&mut empty_out, &[]).is_err());

    // Zero-length header rejected on read
    let mut zero_in = Cursor::new(0u32.to_be_bytes());
    assert!(read_record(&mut zero_in).is_err());

    // Oversized length (> 16 MiB) rejected on read
    let oversized = ((MAX_RECORD_LEN + 1) as u32).to_be_bytes();
    let mut big_in = Cursor::new(oversized);
    assert!(read_record(&mut big_in).is_err());
}

#[test]
fn test_json_frames_roundtrip() {
    let frames = vec![
        WireFrame::DeviceInfo(DeviceInfoPayload {
            device_id: "11111111-2222-3333-4444-555555555555".to_string(),
            name: "Win11-Workstation".to_string(),
            os: "windows".to_string(),
            protocol_version: PROTOCOL_VERSION,
            displays: vec![DisplayDescriptor {
                id: "DISPLAY1".to_string(),
                name: "Dell U2723QE".to_string(),
                x: 0,
                y: 0,
                width: 2560,
                height: 1440,
                width_mm: 597.0,
                height_mm: 336.0,
                dpi_scale: 1.5,
                is_primary: true,
            }],
        }),
        WireFrame::ClipboardTicket(ClipboardTicketPayload {
            ticket_id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee".to_string(),
            mime_types: vec!["text/plain".to_string()],
            byte_length: 5,
            inline_utf8: Some("hello".to_string()),
        }),
        WireFrame::ClipboardPullRequest(ClipboardPullRequestPayload {
            ticket_id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee".to_string(),
            preferred_mime: "image/png".to_string(),
        }),
        WireFrame::FileOffer(FileOfferPayload {
            transfer_id: "fedcba98-7654-4321-8fed-cba987654321".to_string(),
            filename: "report.pdf".to_string(),
            total_bytes: 102400,
            sha256_hex: "ab".repeat(32),
        }),
    ];

    for frame in frames {
        let encoded = frame.encode();
        let decoded = WireFrame::decode(&encoded).expect("decode JSON WireFrame");
        assert_eq!(decoded, frame);
    }
}

#[test]
fn test_golden_crypto_handshake_from_json() {
    let doc = load_test_vectors();
    let crypto = &doc["crypto_handshake"];

    let code = crypto["pairing_code"].as_str().unwrap();
    let client_priv =
        hex_decode_exact::<32>(crypto["client_ephemeral_priv_hex"].as_str().unwrap()).unwrap();
    let server_priv =
        hex_decode_exact::<32>(crypto["server_ephemeral_priv_hex"].as_str().unwrap()).unwrap();
    let client_nonce =
        hex_decode_exact::<16>(crypto["client_nonce_hex"].as_str().unwrap()).unwrap();
    let server_nonce =
        hex_decode_exact::<16>(crypto["server_nonce_hex"].as_str().unwrap()).unwrap();
    let client_device_id =
        hex_decode_exact::<16>(crypto["client_device_id_hex"].as_str().unwrap()).unwrap();
    let server_device_id =
        hex_decode_exact::<16>(crypto["server_device_id_hex"].as_str().unwrap()).unwrap();

    let client_kp = keypair_from_bytes(client_priv);
    let server_kp = keypair_from_bytes(server_priv);

    let pair_secret = derive_pair_secret_from_code(code);
    let shared_c = client_kp.diffie_hellman(&server_kp.public_bytes()).unwrap();
    let shared_s = server_kp.diffie_hellman(&client_kp.public_bytes()).unwrap();
    assert_eq!(shared_c, shared_s, "X25519 shared secret must match symmetrically");

    let keys_c = derive_session_keys(&shared_c, &pair_secret, &client_nonce, &server_nonce).unwrap();
    let keys_s = derive_session_keys(&shared_s, &pair_secret, &client_nonce, &server_nonce).unwrap();
    assert_eq!(keys_c, keys_s);

    let client_hello = ClientHello {
        version: PROTOCOL_VERSION,
        mode: HandshakeMode::PairWithCode,
        client_ephemeral_pub: client_kp.public_bytes(),
        client_nonce,
        client_device_id,
    };
    let ch_bytes = client_hello.to_frame_bytes();

    let mut server_hello = ServerHello {
        version: PROTOCOL_VERSION,
        status: HandshakeStatus::Ok,
        server_ephemeral_pub: server_kp.public_bytes(),
        server_nonce,
        server_device_id,
        server_mac: [0u8; 32],
    };
    let sh_prefix = server_hello.prefix_bytes();
    let server_mac = compute_server_mac(&keys_s.auth_key, &ch_bytes, &sh_prefix);
    server_hello.server_mac = server_mac;
    let sh_bytes = server_hello.to_frame_bytes();
    assert!(verify_mac_constant_time(&server_mac, &server_hello.server_mac));

    let client_mac = compute_client_mac(&keys_c.auth_key, &ch_bytes, &sh_prefix, &server_mac);
    let ca_bytes = ClientAuth { client_mac }.to_frame_bytes();
    assert!(verify_mac_constant_time(&client_mac, &client_mac));

    // Tampered MAC must fail constant-time check
    let mut bad_mac = client_mac;
    bad_mac[0] ^= 0x01;
    assert!(!verify_mac_constant_time(&client_mac, &bad_mac));

    // Bidirectional ChaCha20-Poly1305 seq=0 roundtrip
    let mut ch_client = EncryptedChannel::new_client(&keys_c).unwrap();
    let mut ch_server = EncryptedChannel::new_server(&keys_s).unwrap();

    let c2s_plain = hex_decode(crypto["c2s_seq0_plaintext_hex"].as_str().unwrap()).unwrap();
    let c2s_ct = ch_client.encrypt_record(&c2s_plain).unwrap();
    assert_eq!(c2s_ct.len(), c2s_plain.len() + 16);
    assert_eq!(ch_server.decrypt_record(&c2s_ct).unwrap(), c2s_plain);

    let s2c_plain = hex_decode(crypto["s2c_seq0_plaintext_hex"].as_str().unwrap()).unwrap();
    let s2c_ct = ch_server.encrypt_record(&s2c_plain).unwrap();
    assert_eq!(s2c_ct.len(), s2c_plain.len() + 16);
    assert_eq!(ch_client.decrypt_record(&s2c_ct).unwrap(), s2c_plain);

    // Tampering with ciphertext or replaying seq=0 at seq=1 must fail AEAD authentication
    let mut tampered = c2s_ct.clone();
    tampered[0] ^= 0x80;
    assert!(ch_server.decrypt_record(&tampered).is_err());
    assert!(ch_server.decrypt_record(&c2s_ct).is_err());

    // Compare against compute_golden_crypto_vector() AND any locked expected fields in JSON
    let computed = compute_golden_crypto_vector();
    assert_eq!(computed["pair_secret_hex"], hex_encode(&pair_secret));
    assert_eq!(computed["ecdh_shared_hex"], hex_encode(&shared_c));
    assert_eq!(computed["auth_key_hex"], hex_encode(&keys_c.auth_key));
    assert_eq!(computed["c2s_key_hex"], hex_encode(&keys_c.c2s_key));
    assert_eq!(computed["s2c_key_hex"], hex_encode(&keys_c.s2c_key));
    assert_eq!(computed["ltk_hex"], hex_encode(&keys_c.ltk));
    assert_eq!(computed["client_hello_hex"], hex_encode(&ch_bytes));
    assert_eq!(computed["server_hello_hex"], hex_encode(&sh_bytes));
    assert_eq!(computed["server_mac_hex"], hex_encode(&server_mac));
    assert_eq!(computed["client_auth_hex"], hex_encode(&ca_bytes));
    assert_eq!(computed["client_mac_hex"], hex_encode(&client_mac));
    assert_eq!(computed["c2s_seq0_ciphertext_hex"], hex_encode(&c2s_ct));
    assert_eq!(computed["s2c_seq0_ciphertext_hex"], hex_encode(&s2c_ct));

    if let Some(expected_obj) = crypto["expected"].as_object() {
        for (field, val) in expected_obj {
            if let Some(expected_hex) = val.as_str() {
                if !expected_hex.is_empty() {
                    let actual_hex = computed[field]
                        .as_str()
                        .unwrap_or_else(|| panic!("missing computed field '{field}'"));
                    assert_eq!(
                        actual_hex, expected_hex,
                        "locked golden crypto field '{field}' mismatch"
                    );
                }
            }
        }
    }
}

#[test]
fn test_golden_scancode_mappings_from_json() {
    let doc = load_test_vectors();
    let cases = doc["scancode_mappings"]
        .as_array()
        .expect("scancode_mappings array");
    assert!(!cases.is_empty());

    for case in cases {
        let name = case["name"].as_str().unwrap();
        let hid = case["hid_usage"].as_u64().unwrap() as u8;
        let sc = case["scancode"].as_u64().unwrap() as u16;
        let ext = case["extended"].as_bool().unwrap();

        let mapped = hid_to_scancode(hid)
            .unwrap_or_else(|| panic!("missing scancode for {name} (HID 0x{hid:02x})"));
        assert_eq!(
            mapped,
            WinScancode::new(sc, ext),
            "hid_to_scancode mismatch for {name}"
        );
        assert_eq!(
            scancode_to_hid(sc, ext),
            Some(hid),
            "scancode_to_hid mismatch for {name}"
        );
    }

    // Verify full table bidirectional consistency (except 0x32 Non-US # alias of 0x31)
    for &(hid, sc) in all_mappings() {
        assert_eq!(hid_to_scancode(hid), Some(sc));
        if hid == 0x32 {
            assert_eq!(scancode_to_hid(sc.scancode, sc.extended), Some(0x31));
        } else {
            assert_eq!(
                scancode_to_hid(sc.scancode, sc.extended),
                Some(hid),
                "reverse collision for HID 0x{hid:02x} -> {:?}",
                sc
            );
        }
    }
}

#[test]
fn test_keyboard_state_differ_ordering_and_release() {
    let mut differ = KeyboardStateDiffer::new();

    // Press LeftCtrl + C in one snapshot -> modifier MUST press before regular key
    let t1 = differ.diff(&KeyboardReport::new(0x01, [0x06, 0, 0, 0, 0, 0]));
    assert_eq!(t1, vec![KeyTransition::Down(0xE0), KeyTransition::Down(0x06)]);

    // USB HID rollover phantom [0x01; 6] must preserve held keys
    let t_phantom = differ.diff(&KeyboardReport::new(0x01, [0x01; 6]));
    assert!(t_phantom.is_empty());
    assert_eq!(differ.held_keys(), &[0x06]);

    // Release C while keeping LeftCtrl held
    let t2 = differ.diff(&KeyboardReport::new(0x01, [0; 6]));
    assert_eq!(t2, vec![KeyTransition::Up(0x06)]);

    // Press V while keeping LeftCtrl held, then release_all() -> V releases before LeftCtrl
    let t3 = differ.diff(&KeyboardReport::new(0x01, [0x19, 0, 0, 0, 0, 0]));
    assert_eq!(t3, vec![KeyTransition::Down(0x19)]);

    let released = differ.release_all();
    assert_eq!(
        released,
        vec![KeyTransition::Up(0x19), KeyTransition::Up(0xE0)]
    );
    assert_eq!(differ.held_modifiers(), 0);
    assert!(differ.held_keys().is_empty());
}

#[test]
fn test_discovery_packet_and_host_parser() {
    assert_eq!(
        parse_host_port("192.168.1.42:58221").unwrap(),
        ("192.168.1.42".to_string(), 58221)
    );
    assert_eq!(
        parse_host_port("macbook.local").unwrap(),
        ("macbook.local".to_string(), DEFAULT_LAN_PORT)
    );
    assert_eq!(
        parse_host_port("[::1]:60000").unwrap(),
        ("::1".to_string(), 60000)
    );
    assert_eq!(
        parse_host_port("::1").unwrap(),
        ("::1".to_string(), DEFAULT_LAN_PORT)
    );
    assert!(parse_host_port("").is_err());
    assert!(parse_host_port("127.0.0.1:0").is_err());
    assert!(parse_host_port("127.0.0.1:notaport").is_err());

    let query = build_ptr_query(BTSCREEN_SERVICE_TYPE);
    assert!(is_service_ptr_query(&query, BTSCREEN_SERVICE_TYPE));

    let announcement = build_service_announcement(
        "Cheng-MacBook-Pro",
        BTSCREEN_SERVICE_TYPE,
        "cheng-mbp.local.",
        Ipv4Addr::new(192, 168, 10, 25),
        58221,
        &[("v", "1"), ("os", "macos")],
        120,
    );
    assert!(!is_service_ptr_query(&announcement, BTSCREEN_SERVICE_TYPE));

    let hosts = parse_mdns_response(&announcement, None);
    assert_eq!(hosts.len(), 1);
    assert_eq!(hosts[0].instance_name, "Cheng-MacBook-Pro");
    assert_eq!(hosts[0].host, "cheng-mbp.local");
    assert_eq!(hosts[0].port, 58221);
    assert_eq!(hosts[0].ip, Some(IpAddr::V4(Ipv4Addr::new(192, 168, 10, 25))));
    assert_eq!(hosts[0].txt.get("v").map(String::as_str), Some("1"));
    assert_eq!(hosts[0].txt.get("os").map(String::as_str), Some("macos"));
}
