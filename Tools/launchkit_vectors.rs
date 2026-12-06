// Generates Tests/EPTLaunchKitTests/Fixtures/ironsight-vectors.json. Put it in a checkout of
// ironsight (https://github.com/divotmaker/ironsight, commit e03bca49) as
// examples/launchkit_vectors.rs and run:
//   cargo run --features testing,serde --example launchkit_vectors -- <out.json>
// Built on ironsight ((c) 2026 Eric Thill, MIT OR Apache-2.0); see NOTICE.

//! Dumps reference vectors for EPT LaunchKit's Swift port: codec values, command encodings,
//! fixture decodes and client transcripts against `FakeDevice::mevo_plus()`.
//!
//! cargo run --offline --features testing,serde --example launchkit_vectors -- <out.json>

use std::cell::RefCell;
use std::collections::VecDeque;
use std::io::{self, Read, Write};
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use ironsight::protocol::camera::{CamConfig, CamState, CamConfigReq};
use ironsight::protocol::config::{
    AvrConfigCmd, ModeSet, ParamData, ParamReadReq, ParamValue, RadarCal, MODE_LIMITED_FLIGHT,
};
use ironsight::protocol::handshake::{CalDataReq, CalParamReq, NetConfigReq, ProdInfoReq, TimeSync};
use ironsight::protocol::shot::{ClubResult, FlightResult, FlightResultV1, SpinResult};
use ironsight::protocol::status::StatusPoll;
use ironsight::protocol::Command;
use ironsight::testing::{fixtures, mevo_plus_dsp_status, shot_text, CameraFault, FakeDevice, Shot};
use ironsight::{
    AvrSettings, BinaryClient, BinaryConnection, BinaryEvent, BusAddr, FrameSplitter, MevoSettings,
    RawFrame, ShotDatum,
};
use serde_json::{json, Value};

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

// ---------------------------------------------------------------------------
// A FakeDevice behind a rule that can rewrite the replies to each request.
// ---------------------------------------------------------------------------

type Rule = Box<dyn FnMut(&RawFrame, Vec<RawFrame>) -> Vec<RawFrame>>;

struct ScriptState {
    out: VecDeque<u8>,
    splitter: FrameSplitter,
    rule: Rule,
}

#[derive(Clone)]
struct Scripted {
    dev: FakeDevice,
    st: Rc<RefCell<ScriptState>>,
}

impl Scripted {
    fn new(dev: FakeDevice, rule: Rule) -> Self {
        Self {
            dev,
            st: Rc::new(RefCell::new(ScriptState {
                out: VecDeque::new(),
                splitter: FrameSplitter::new(),
                rule,
            })),
        }
    }

    fn drain_device(&mut self) -> Vec<u8> {
        let mut bytes = Vec::new();
        let mut buf = [0u8; 4096];
        loop {
            match self.dev.read(&mut buf) {
                Ok(n) if n > 0 => bytes.extend_from_slice(&buf[..n]),
                _ => break,
            }
        }
        bytes
    }
}

impl Read for Scripted {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let pushed = self.drain_device();
        let mut st = self.st.borrow_mut();
        st.out.extend(pushed);
        if st.out.is_empty() {
            return Err(io::ErrorKind::WouldBlock.into());
        }
        let n = buf.len().min(st.out.len());
        for (b, v) in buf.iter_mut().zip(st.out.drain(..n)) {
            *b = v;
        }
        Ok(n)
    }
}

impl Write for Scripted {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let frames = self.st.borrow_mut().splitter.feed(buf);
        for wire in frames {
            let req = RawFrame::parse(&wire).unwrap();
            self.dev.write_all(&wire)?;
            let bytes = self.drain_device();
            let mut split = FrameSplitter::new();
            let replies: Vec<RawFrame> = split
                .feed(&bytes)
                .iter()
                .map(|w| RawFrame::parse(w).unwrap())
                .collect();
            let mut st = self.st.borrow_mut();
            let replies = (st.rule)(&req, replies);
            for r in replies {
                st.out.extend(r.encode());
            }
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn frame(src: BusAddr, type_id: u8, payload: Vec<u8>) -> RawFrame {
    RawFrame { dest: BusAddr::App, src, type_id, payload }
}

fn pass() -> Rule {
    Box::new(|_, r| r)
}

/// Answers a shot result request (0x6D) with the fixture club result when the device has none.
fn club_reply() -> Rule {
    Box::new(|req, r| {
        if req.type_id == 0x6D && r.is_empty() {
            return vec![frame(BusAddr::Avr, 0xED, fixtures::XI_SHOT_ED.to_vec())];
        }
        r
    })
}

// ---------------------------------------------------------------------------
// Transcript runner
// ---------------------------------------------------------------------------

#[derive(Default)]
struct Io {
    recv: Option<String>,
    sent: Vec<String>,
}

struct Runner {
    client: BinaryClient<Scripted>,
    io: Arc<Mutex<Io>>,
    t0: Instant,
    t_ms: u64,
    poll: usize,
    steps: Vec<Value>,
    ops: Vec<Value>,
    advances: Vec<Value>,
    pushes_dev: FakeDevice,
}

impl Runner {
    fn new(dev: FakeDevice, rule: Rule) -> Self {
        let stream = Scripted::new(dev.clone(), rule);
        let mut conn = BinaryConnection::new(stream);
        let io = Arc::new(Mutex::new(Io::default()));
        let a = io.clone();
        conn.set_on_send(move |cmd, dest| {
            a.lock().unwrap().sent.push(hex(&cmd.encode(dest).encode()));
        });
        let b = io.clone();
        conn.set_on_recv(move |env| {
            let f = frame(env.src, env.type_id, env.raw.clone());
            b.lock().unwrap().recv = Some(hex(&f.encode()));
        });
        Self {
            client: BinaryClient::new(conn),
            io,
            t0: Instant::now(),
            t_ms: 0,
            poll: 0,
            steps: vec![],
            ops: vec![],
            advances: vec![],
            pushes_dev: dev,
        }
    }

    fn op(&mut self, op: Value) {
        let mut op = op;
        op["poll"] = json!(self.poll);
        match op["op"].as_str().unwrap() {
            "handshake" => self.client.handshake(),
            "arm" => self.client.arm(),
            "configureCamWarmup" => self.client.configure_cam(CamConfig::warmup_preset()),
            "configureMevo" => self.client.configure_avr(probe_settings()),
            "configureModeOnly" => self
                .client
                .configure_avr(AvrSettings::mode_only(op["mode"].as_u64().unwrap() as u8)),
            other => panic!("{other}"),
        }
        self.ops.push(op);
    }

    fn push(&self, f: RawFrame) {
        self.pushes_dev.push(f.src, f.type_id, f.payload);
    }

    /// One poll; returns the event name, or Err(error name).
    fn step(&mut self) -> Result<Option<String>, String> {
        let now = self.t0 + Duration::from_millis(self.t_ms);
        let r = self.client.poll_at(now);
        let io = std::mem::take(&mut *self.io.lock().unwrap());
        let (event, error) = match &r {
            Ok(Some(e)) => (Some(ev_name(e)), None),
            Ok(None) => (None, None),
            Err(e) => (None, Some(format!("{e:?}"))),
        };
        if io.recv.is_some() || !io.sent.is_empty() || event.is_some() || error.is_some() {
            self.steps.push(json!({
                "poll": self.poll, "tMs": self.t_ms, "recv": io.recv, "sent": io.sent,
                "event": event, "error": error,
            }));
        }
        self.poll += 1;
        match r {
            Ok(Some(_)) => Ok(event),
            Ok(None) => {
                self.t_ms += 1;
                Ok(None)
            }
            Err(_) => Err(error.unwrap()),
        }
    }

    /// Poll until an event whose name starts with `prefix` (or an error), at most `max_ms`.
    fn until(&mut self, prefix: &str, max_ms: u64) -> Result<String, String> {
        let end = self.t_ms + max_ms;
        while self.t_ms < end {
            if let Some(e) = self.step()?
                && e.starts_with(prefix)
            {
                return Ok(e);
            }
        }
        for s in self.steps.iter().rev().take(6) { eprintln!("{s}"); }
        panic!("no {prefix} within {max_ms} ms");
    }

    fn connect_and_arm(&mut self) {
        self.op(json!({"op": "handshake"}));
        self.until("handshake", 10_000).unwrap();
        self.op(json!({"op": "configureMevo"}));
        self.op(json!({"op": "configureCamWarmup"}));
        self.op(json!({"op": "arm"}));
        self.until("armed", 40_000).unwrap();
    }

    fn finish(self, name: &str, result: &str, about: &str) -> Value {
        json!({
            "name": name, "about": about, "polls": self.poll, "result": result,
            "ops": self.ops, "advances": self.advances, "steps": self.steps,
        })
    }
}

fn probe_settings() -> AvrSettings {
    MevoSettings::new(
        MODE_LIMITED_FLIGHT,
        0,
        1.0,
        0.0381,
        RadarCal { range_mm: 2438, height_mm: 25 },
    )
    .into()
}

fn ev_name(e: &BinaryEvent) -> String {
    match e {
        BinaryEvent::Handshake(_) => "handshake".into(),
        BinaryEvent::Disarmed => "disarmed".into(),
        BinaryEvent::Configured => "configured".into(),
        BinaryEvent::Armed => "armed".into(),
        BinaryEvent::Trigger => "trigger".into(),
        BinaryEvent::ShotDatum(d) => match d {
            ShotDatum::Flight(_) => "datum:D4".into(),
            ShotDatum::FlightV1(_) => "datum:E8".into(),
            ShotDatum::Club(_) => "datum:ED".into(),
            ShotDatum::Spin(_) => "datum:EF".into(),
            _ => "datum:?".into(),
        },
        BinaryEvent::ShotComplete(s) => format!(
            "shotComplete:{}{}{}",
            if s.flight.is_some() { "D4" } else { "" },
            if s.club.is_some() { "ED" } else { "" },
            if s.spin.is_some() { "EF" } else { "" }
        ),
        BinaryEvent::Keepalive(_) => "keepalive".into(),
        BinaryEvent::StepRefused(_) => "stepRefused".into(),
        BinaryEvent::CameraSetupUnfinished { step, refused, .. } => {
            format!("cameraUnfinished:{step}:{}", refused.is_some())
        }
        BinaryEvent::Message(env) => format!("message:{:02X}", env.type_id),
        _ => "other".into(),
    }
}

fn avr(type_id: u8, payload: Vec<u8>) -> RawFrame {
    frame(BusAddr::Avr, type_id, payload)
}

fn text_frame(text: &str) -> RawFrame {
    avr(0xE5, shot_text(text))
}

fn push_frames(r: &Runner, frames: Vec<RawFrame>) {
    for f in frames {
        r.push(f);
    }
}

// ---------------------------------------------------------------------------
// Scenarios
// ---------------------------------------------------------------------------

fn full_session() -> Value {
    let mut r = Runner::new(FakeDevice::mevo_plus(), pass());
    r.connect_and_arm();
    r.until("keepalive", 5_000).unwrap();
    r.until("keepalive", 5_000).unwrap();
    for shot in [Shot::xi_full_swing(), Shot::xi_full_swing()] {
        r.pushes_dev.push_shot(&shot);
        r.until("shotComplete", 10_000).unwrap();
    }
    // An unsolicited DSP status while armed and idle.
    r.push(frame(BusAddr::Dsp, 0xAA, mevo_plus_dsp_status(80, 30.0, true)));
    r.until("message:AA", 1_000).unwrap();
    r.until("keepalive", 5_000).unwrap();
    r.finish("full_session", "ok", "handshake, configure, camera, arm, keepalives, two shots, an unsolicited DSP status")
}

fn armed_on_connect() -> Value {
    let dev = FakeDevice::mevo_plus();
    let mut status = mevo_plus_dsp_status(87, 31.0, false);
    status[1] = 6;
    dev.set_dsp_status(status);
    let mut disarmed = false;
    let rule: Rule = Box::new(move |req, mut replies| {
        if req.type_id == 0xB0 && req.payload == [0x01, 0x00] && !disarmed {
            disarmed = true;
            replies.push(avr(0xE3, b"  ARMED CANCELLED\0".to_vec()));
            replies.push(avr(0xB1, vec![0x02, 0x00, 0x00]));
            replies.push(frame(BusAddr::Dsp, 0xE3, b"System State 5\0".to_vec()));
        }
        replies
    });
    let mut r = Runner::new(dev, rule);
    r.op(json!({"op": "handshake"}));
    r.until("handshake", 10_000).unwrap();
    r.op(json!({"op": "configureMevo"}));
    r.op(json!({"op": "arm"}));
    r.until("disarmed", 10_000).unwrap();
    r.until("armed", 40_000).unwrap();
    r.finish("armed_on_connect", "ok", "DSP state 6 at handshake: the client disarms before configuring")
}

fn pi_first_armed() -> Value {
    let held = Rc::new(RefCell::new(None::<RawFrame>));
    let h = held.clone();
    let rule: Rule = Box::new(move |req, replies| {
        if req.type_id == 0xB0 && req.payload == [0x01, 0x01] {
            let mut keep = vec![];
            for f in replies {
                if f.type_id == 0xE3 {
                    *h.borrow_mut() = Some(f);
                } else {
                    keep.push(f);
                }
            }
            return keep;
        }
        let mut replies = replies;
        if req.dest == BusAddr::Pi && req.type_id == 0xAA
            && let Some(f) = h.borrow_mut().take()
        {
            replies.push(f);
        }
        replies
    });
    let mut r = Runner::new(FakeDevice::mevo_plus(), rule);
    r.connect_and_arm();
    r.finish("pi_first_armed", "ok", "older firmware: PI status before the ARMED text")
}

fn arm_refused() -> Value {
    let mut refusals = 0;
    let rule: Rule = Box::new(move |req, replies| {
        if req.type_id == 0xB0 && req.payload == [0x01, 0x01] && refusals < 2 {
            refusals += 1;
            return vec![avr(0x94, vec![0x02, 0x30, 0x30])];
        }
        replies
    });
    let mut r = Runner::new(FakeDevice::mevo_plus(), rule);
    r.connect_and_arm();
    r.finish("arm_refused", "ok", "two 0x94 refusals of the arm restart it from the DSP poll")
}

fn startup_repoll() -> Value {
    let mut refusals = 0;
    let rule: Rule = Box::new(move |req, replies| {
        if req.dest == BusAddr::Avr && req.type_id == 0xAA && refusals < 2 {
            refusals += 1;
            return vec![avr(0x94, vec![0x02, 0x30, 0x2A])];
        }
        replies
    });
    let mut r = Runner::new(FakeDevice::mevo_plus(), rule);
    r.connect_and_arm();
    r.finish("startup_repoll", "ok", "a starting AVR refuses status polls twice; re-polled each second")
}

fn camera_fault(name: &str, fault: CameraFault) -> Value {
    let dev = FakeDevice::mevo_plus();
    let mut r = Runner::new(dev.clone(), pass());
    r.op(json!({"op": "handshake"}));
    r.until("handshake", 10_000).unwrap();
    dev.set_camera_fault(Some(fault));
    r.op(json!({"op": "configureMevo"}));
    r.op(json!({"op": "configureCamWarmup"}));
    r.op(json!({"op": "arm"}));
    r.until("armed", 40_000).unwrap();
    r.finish(name, "ok", "camera setup unfinished: warning, the arm still runs")
}

fn missing_idle() -> Value {
    let mut r = Runner::new(FakeDevice::mevo_plus(), club_reply());
    r.connect_and_arm();
    push_frames(
        &r,
        vec![
            text_frame("BALL TRIGGER: 63 ms"),
            avr(0xE8, fixtures::XI_SHOT_E8.to_vec()),
            text_frame("PROCESSED"),
            avr(0xD4, fixtures::XI_SHOT_D4.to_vec()),
            avr(0xED, fixtures::XI_SHOT_ED.to_vec()),
            avr(0xEF, fixtures::XI_SHOT_EF.to_vec()),
        ],
    );
    r.until("shotComplete", 10_000).unwrap();
    r.finish("missing_idle", "ok", "D4 after PROCESSED and no IDLE: re-armed 3 s after the D4")
}

fn slow_idle() -> Value {
    let mut r = Runner::new(FakeDevice::mevo_plus(), club_reply());
    r.connect_and_arm();
    push_frames(
        &r,
        vec![
            text_frame("BALL TRIGGER: 63 ms"),
            avr(0xE8, fixtures::XI_SHOT_E8.to_vec()),
            avr(0xD4, fixtures::XI_SHOT_D4.to_vec()),
            avr(0xED, fixtures::XI_SHOT_ED.to_vec()),
            avr(0xEF, fixtures::XI_SHOT_EF.to_vec()),
            text_frame("PROCESSED"),
        ],
    );
    for _ in 0..5000 {
        r.step().unwrap();
    }
    push_frames(&r, vec![text_frame("IDLE"), avr(0xB1, vec![0x02, 0x00, 0x00])]);
    r.until("shotComplete", 10_000).unwrap();
    r.finish("slow_idle", "ok", "IDLE 5 s after PROCESSED: the re-arm waits for it")
}

fn watchdog() -> Value {
    let mut r = Runner::new(FakeDevice::mevo_plus(), pass());
    r.connect_and_arm();
    r.push(text_frame("BALL TRIGGER: 63 ms"));
    let err = loop {
        match r.step() {
            Ok(_) => {}
            Err(e) => break e,
        }
        assert!(r.t_ms < 60_000);
    };
    r.finish("watchdog", &err, "BALL TRIGGER and nothing more: the 30 s trigger watchdog ends the session")
}

fn revised_d4() -> Value {
    let mut r = Runner::new(FakeDevice::mevo_plus(), pass());
    r.connect_and_arm();
    let mut revised = fixtures::XI_SHOT_D4.to_vec();
    // Launch speed (offset 16, int24 /1000) 40.000 m/s, carry (25) 90.000 m.
    revised[16..19].copy_from_slice(&[0x00, 0x9C, 0x40]);
    revised[25..28].copy_from_slice(&[0x01, 0x5F, 0x90]);
    let shot = Shot::new(
        63,
        BusAddr::Avr,
        [
            (0xE8, fixtures::XI_SHOT_E8.to_vec()),
            (0xD4, fixtures::XI_SHOT_D4.to_vec()),
            (0xD4, revised),
            (0xED, fixtures::XI_SHOT_ED.to_vec()),
            (0xEF, fixtures::XI_SHOT_EF.to_vec()),
            (0x7E, vec![0x03, 0x01, 0x02, 0x03]),
        ],
        fixtures::XI_SHOT_ED.to_vec(),
    );
    r.pushes_dev.push_shot(&shot);
    r.until("shotComplete", 10_000).unwrap();
    r.finish("revised_d4", "ok", "E8, D4, a revised D4, ED, EF and an unknown type in one shot")
}

fn unsolicited_during_shot() -> Value {
    let mut r = Runner::new(FakeDevice::mevo_plus(), club_reply());
    r.connect_and_arm();
    push_frames(
        &r,
        vec![
            text_frame("BALL TRIGGER: 63 ms"),
            frame(BusAddr::Dsp, 0xAA, mevo_plus_dsp_status(80, 30.0, false)),
            avr(0xE8, fixtures::XI_SHOT_E8.to_vec()),
            avr(0xD4, fixtures::XI_SHOT_D4.to_vec()),
            frame(BusAddr::Dsp, 0xE3, b"Clubimpact at Epoch 123\0".to_vec()),
            avr(0xED, fixtures::XI_SHOT_ED.to_vec()),
            avr(0xEF, fixtures::XI_SHOT_EF.to_vec()),
            text_frame("PROCESSED"),
            frame(BusAddr::Dsp, 0xAA, mevo_plus_dsp_status(80, 30.0, false)),
            text_frame("IDLE"),
            avr(0xB1, vec![0x02, 0x00, 0x00]),
        ],
    );
    r.until("shotComplete", 10_000).unwrap();
    r.until("keepalive", 5_000).unwrap();
    r.finish("unsolicited_during_shot", "ok", "unsolicited DSP status and text frames inside a shot")
}

fn mode_change() -> Value {
    let mut r = Runner::new(FakeDevice::mevo_plus(), pass());
    r.connect_and_arm();
    r.op(json!({"op": "configureModeOnly", "mode": 8}));
    r.op(json!({"op": "arm"}));
    r.until("disarmed", 10_000).unwrap();
    r.until("configured", 10_000).unwrap();
    r.until("armed", 40_000).unwrap();
    r.finish("mode_change", "ok", "armed device reconfigured with the mode alone: disarm, mode, re-arm")
}

// ---------------------------------------------------------------------------
// Static vectors
// ---------------------------------------------------------------------------

fn codec_vectors() -> Value {
    let values = [
        1.0, -1.0, 12.5, 100.0, 0.0254, -2.3, 0.001, 999.999, 0.0381, 0.8, 1.0, 0.0, -1.0, 3.0e-7,
        123456.789,
    ];
    let enc: Vec<Value> = values
        .iter()
        .map(|&v| {
            let pv = ParamValue { param_id: 0x26, value: ParamData::Float40(v) };
            let p = pv.encode();
            json!({"value": v, "hex": hex(&p[4..9])})
        })
        .collect();
    let int24: Vec<Value> = [0, 1, -1, 0x7F_FFFF, -0x80_0000, 42, -42, 2438]
        .iter()
        .map(|&v: &i32| {
            let pv = ParamValue { param_id: 0x06, value: ParamData::Int24(v) };
            json!({"value": v, "hex": hex(&pv.encode()[4..7])})
        })
        .collect();
    json!({"float40": enc, "int24": int24})
}

fn command_vectors() -> Value {
    let cmds: Vec<(&str, Command, BusAddr)> = vec![
        ("statusDsp", Command::StatusPoll(StatusPoll { pi_mode: false }), BusAddr::Dsp),
        ("statusAvr", Command::StatusPoll(StatusPoll { pi_mode: false }), BusAddr::Avr),
        ("statusPi", Command::StatusPoll(StatusPoll { pi_mode: true }), BusAddr::Pi),
        ("modeSet9", Command::ModeSet(ModeSet { mode: 9 }), BusAddr::Avr),
        ("arm", Command::AvrConfigCmd(AvrConfigCmd { arm: true }), BusAddr::Avr),
        ("gate", Command::AvrConfigCmd(AvrConfigCmd { arm: false }), BusAddr::Avr),
        ("paramRead0C", Command::ParamReadReq(ParamReadReq { param_id: 0x0C }), BusAddr::Avr),
        ("ballType1", Command::ParamValue(ParamValue { param_id: 0x06, value: ParamData::Int24(1) }), BusAddr::Avr),
        ("teeHeight", Command::ParamValue(ParamValue { param_id: 0x26, value: ParamData::Float40(0.0381) }), BusAddr::Avr),
        ("radarCal", Command::RadarCal(RadarCal { range_mm: 2438, height_mm: 25 }), BusAddr::Avr),
        ("dspQuery", Command::DspQuery, BusAddr::Dsp),
        ("configQuery", Command::ConfigQuery, BusAddr::Avr),
        ("avrConfigQuery", Command::AvrConfigQuery, BusAddr::Avr),
        ("devInfo", Command::DevInfoReq, BusAddr::Pi),
        ("prodInfo8", Command::ProdInfoReq(ProdInfoReq { sub_query: 0x08 }), BusAddr::Dsp),
        ("netConfigPw", Command::NetConfigReq(NetConfigReq { query_password: true }), BusAddr::Pi),
        ("calParam", Command::CalParamReq(CalParamReq), BusAddr::Avr),
        ("calData", Command::CalDataReq(CalDataReq { sub_cmd: 3, payload: CalDataReq::encode_factory() }), BusAddr::Avr),
        ("timeSync", Command::TimeSync(TimeSync { epoch: 1_765_000_000, session: 0, tail: [0, 1] }), BusAddr::Avr),
        ("camState1", Command::CamState(CamState { state: 1 }), BusAddr::Pi),
        ("camWarmup", Command::CamConfig(CamConfig::warmup_preset()), BusAddr::Pi),
        ("camConfigReq", Command::CamConfigReq(CamConfigReq), BusAddr::Pi),
        ("shotDataAck", Command::ShotDataAck, BusAddr::Avr),
        ("shotResultReq", Command::ShotResultReq, BusAddr::Avr),
    ];
    cmds.into_iter()
        .map(|(n, c, d)| json!({"name": n, "hex": hex(&c.encode(d).encode())}))
        .collect()
}

fn fixture_vectors() -> Value {
    let d4 = |n: &str, p: &[u8]| {
        let v = serde_json::to_value(FlightResult::decode(p).unwrap()).unwrap();
        json!({"name": n, "type": 0xD4, "payload": hex(p), "decoded": v})
    };
    let e8 = |n: &str, p: &[u8]| {
        let v = serde_json::to_value(FlightResultV1::decode(p).unwrap()).unwrap();
        json!({"name": n, "type": 0xE8, "payload": hex(p), "decoded": v})
    };
    let ed = |n: &str, p: &[u8]| {
        let v = serde_json::to_value(ClubResult::decode(p).unwrap()).unwrap();
        json!({"name": n, "type": 0xED, "payload": hex(p), "decoded": v})
    };
    let ef = |n: &str, p: &[u8]| {
        let v = serde_json::to_value(SpinResult::decode(p).unwrap()).unwrap();
        json!({"name": n, "type": 0xEF, "payload": hex(p), "decoded": v})
    };
    json!([
        e8("XI_SHOT_E8", fixtures::XI_SHOT_E8),
        d4("XI_SHOT_D4", fixtures::XI_SHOT_D4),
        ed("XI_SHOT_ED", fixtures::XI_SHOT_ED),
        ef("XI_SHOT_EF", fixtures::XI_SHOT_EF),
        e8("XI_DRAW_E8", fixtures::XI_DRAW_E8),
        d4("XI_DRAW_D4", fixtures::XI_DRAW_D4),
        e8("XI_CHIP_E8", fixtures::XI_CHIP_E8),
        ed("XI_CHIP_ED", fixtures::XI_CHIP_ED),
        e8("XI_NO_READ_E8", fixtures::XI_NO_READ_E8),
        ed("XI_NO_READ_ED", fixtures::XI_NO_READ_ED),
    ])
}

fn main() {
    let out = std::env::args().nth(1).expect("output path");
    let transcripts = vec![
        full_session(),
        armed_on_connect(),
        pi_first_armed(),
        arm_refused(),
        startup_repoll(),
        camera_fault("camera_readback_ignored", CameraFault::Ignore(0x83)),
        camera_fault("camera_start_refused", CameraFault::Refuse(0x81)),
        missing_idle(),
        slow_idle(),
        watchdog(),
        revised_d4(),
        unsolicited_during_shot(),
        mode_change(),
    ];
    let doc = json!({
        "source": "ironsight e03bca49 (MIT OR Apache-2.0, (c) 2026 Eric Thill), examples/launchkit_vectors.rs",
        "codec": codec_vectors(),
        "commands": command_vectors(),
        "fixtures": fixture_vectors(),
        "transcripts": transcripts,
    });
    std::fs::write(&out, serde_json::to_string_pretty(&doc).unwrap()).unwrap();
    println!("wrote {out}");
}
