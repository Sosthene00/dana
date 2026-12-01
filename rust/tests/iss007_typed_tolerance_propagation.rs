//! ISS-007 typed-tolerance propagation regression test (card t_d38847bf).
//!
//! Pins the dana-side guarantee that the esc dependency actually behaves as the
//! frigate wire demands: `blockchain.scripthash.subscribe` pushes shaped as
//! Frigate 1.4.1's named object `{"scripthash":…,"status":…}` — including a
//! missing or null `status` — must deserialize into `Notification::ScriptHash`,
//! the push path that delivers candidate outputs after a silent payment.
//!
//! Against the pre-ISS-007 pin (iss001-frigate-header-params @2b9c23e) these
//! pushes fail deserialization and are skipped by the survival patch, which is
//! exactly the owner live-test failure of 2026-12-01 (payment confirmed and
//! indexed by frigate, zero candidates surfaced).

use electrum_streaming_client::notification::Notification;
use electrum_streaming_client::serde_json;
use electrum_streaming_client::RawIncoming;

const HASH: &str = "e0a5b3d347536e18579df8e7fa02a4ba00098d306a7d504440f78108638dcd0c";
const STATUS: &str = "f35290a17d0b2c1c4d1f2f4fd0be2f5ef3ea4a04a9db2bcbcc3ee77c194cafe2";

fn push(params: &str) -> Notification {
    let line = format!(
        r#"{{"jsonrpc":"2.0","method":"blockchain.scripthash.subscribe","params":{params}}}"#
    );
    let raw: RawIncoming = serde_json::from_str(&line).expect("wire line is valid JSON");
    match raw {
        RawIncoming::Notification(rn) => {
            Notification::new(&rn).expect("frigate push must deserialize into a typed variant")
        }
        other => panic!("expected a notification, got {other:?}"),
    }
}

fn assert_scripthash(n: Notification, expected_status: Option<&str>) {
    match n {
        Notification::ScriptHash(sh) => {
            assert_eq!(sh.script_hash().to_string(), HASH);
            assert_eq!(
                sh.script_status().map(|s| s.to_string()),
                expected_status.map(|s| s.to_string())
            );
        }
        other => panic!("expected Notification::ScriptHash, got {other:?}"),
    }
}

#[test]
fn frigate_named_object_with_status_parses() {
    let n = push(r#"{"scripthash":"e0a5b3d347536e18579df8e7fa02a4ba00098d306a7d504440f78108638dcd0c","status":"f35290a17d0b2c1c4d1f2f4fd0be2f5ef3ea4a04a9db2bcbcc3ee77c194cafe2"}"#);
    assert_scripthash(n, Some(STATUS));
}

#[test]
fn frigate_named_object_missing_status_parses() {
    let n = push(r#"{"scripthash":"e0a5b3d347536e18579df8e7fa02a4ba00098d306a7d504440f78108638dcd0c"}"#);
    assert_scripthash(n, None);
}

#[test]
fn frigate_named_object_null_status_parses() {
    let n = push(r#"{"scripthash":"e0a5b3d347536e18579df8e7fa02a4ba00098d306a7d504440f78108638dcd0c","status":null}"#);
    assert_scripthash(n, None);
}
