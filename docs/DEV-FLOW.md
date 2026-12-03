# DEV-FLOW — user-POV testing loop (dev-flow upgrade, t_e19738fc)

Owner AFK reflection 2026-12-03: a live end-to-end run (Core address → 25k sats → mempool
push → graduation → exactly-once) was spec-green at every layer (logs, DB, tip) while the
owner, watching the screen, caught the one defect no generated check saw — the sync
progress bar never cleared after graduation (t_c38a2872). Diagnosis: our live tests verify
SPEC COMPLIANCE; nobody plays the user. This file codifies the adopted dev-flow upgrade.
Proposal order: P4 + P3 (contracts, zero-code) → P2 (miner unit) → P1 (journey scripts,
real work) → P5 (loop integration).

## P2 (ADOPTED) — persistent miner unit, kill the silent freeze

`mine.sh` died with its ssh session (2026-12-03: tip frozen ~70 min, discovered only when
asked). The regtest miner now runs as a `systemctl --user` unit so the chain always flows
during work hours:

`~/.config/systemd/user/bitcoind-miner-regtest.service` on the code host:

```ini
[Unit]
Description=Regtest miner: one block every 20s (frigate rig)
After=default.target

[Service]
ExecStart=/home/hermes/regtest-frigate/mine.sh
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
```

Rules:
- Enable once: `systemctl --user daemon-reload && systemctl --user enable --now bitcoind-miner-regtest.service`.
- A frozen-chain test STOPS the unit explicitly (`systemctl --user stop bitcoind-miner-regtest`)
  — a deliberate, recorded freeze, never an accidental death — and restarts it after.
- This touches ONLY the miner. It does not restart or reconfigure `frigate-regtest.service`
  (see the lane PIPELINE frigate lifecycle/perimeter rules; exactly two sanctioned frigate
  restart triggers remain).
- `mine-slow.sh` (1 block / 60s) remains available for slow-cadence scenarios; run it by
  hand only while the unit is stopped, to avoid two miners racing the tip.

## P3 (ADOPTED) — owner-defect intake contract

When the owner reports ANY screen symptom in chat, the worker performs ONE pass, no
round-trip, in this order:

1. EVIDENCE: capture live logcat + pull the wallet DB + judge which backend layers are
   green (log layer, DB layer, tip equality vs bitcoind). Facts, not opinions.
2. FILE: a Finding card with the owner's symptom as the AUTHORITATIVE verdict, the
   green-layer list, B-ID mapping, and rig/fixture state.
3. REPLY: card id + what the fix worker must NOT re-debug (the green layers).

The owner never files anything. The agent never disputes the report with DB-green
arguments — "backend green, UI wrong" IS the defect class this contract exists for.

## P4 (ADOPTED) — stage the stimulus before handing out an address

The 2026-12-03 capture started when the owner said "watch the logs"; the send landed ~3 s
later (luck: logcat ring rotates flutter lines in ~20 min). Contract: the moment an
address is handed out for a live send, BEFORE the owner touches the wallet, the worker
must have: live logcat capture running, verified rig state (bitcoind tip advancing,
miner unit active, frigate subscription held — `blockchain.headers.subscribe` health).

## P1 (PROPOSED — arbitration pending) — user-journey lane

Standing user-smoke leg triggered whenever a wallet-side fix lands: drive the emulator
through real journeys asserted on USER INTENT, not B-IDs — fresh wallet → receive screen →
payment → pending line visible → mine → confirm + pending line gone → all spinners/bars/
banners back to idle; send flow end-to-end; history coherent; balance arithmetic correct
on screen at every step; idle wallet ≥3 sync cadences with nothing spinning or stale.
Verdicts are Finding cards, not pass/fail. Fix cards gain a mandatory acceptance line:
"user-journey leg green on emulator", distinct from logcat/DB evidence. Tooling:
extend `rust/tests/rig_b81_device_ui.py` (Transact-tab over adb) with journey scripts.
OPEN (owner arbitration): emulator-only or also Pixel 6a?

## P5 (PROPOSED — arbitration pending, depends on P1) — loop integration

When the unified dana-dev-loop tick drains both lanes, run the P1 user-journey soak on the
emulator before emitting JANITOR; findings create cards and re-arm the lane.
OPEN (owner arbitration): soak nightly or per-landed-fix?

## Status

- Adopted and live: P2, P3, P4 (this commit; P2 unit installed on the code host 2026-12-03).
- Blocked on owner arbitration: P1 scope, P5 cadence.
