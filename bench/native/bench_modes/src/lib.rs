use rayon::prelude::*;
use rustler::{Binary, Encoder, Env, LocalPid, OwnedEnv, ResourceArc};
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::Mutex;

mod atoms {
    rustler::atoms! { call, done }
}

#[rustler::nif]
fn add(a: i64, b: i64) -> i64 {
    a + b
}

#[rustler::nif]
fn size(data: Binary) -> u64 {
    data.len() as u64
}

// Input of any size, so it has to run where a long call does no harm.
#[rustler::nif(schedule = "DirtyCpu")]
fn xor(data: Binary) -> u8 {
    data.iter().fold(0, |t, b| t ^ b)
}

// Rustler cannot call an Elixir function and wait for it. This does it by hand: the work runs on
// another thread, asks the caller by message, and waits for `reply`.
struct Call(Mutex<Sender<i64>>);
#[rustler::resource_impl]
impl rustler::Resource for Call {}

static NEXT: AtomicI64 = AtomicI64::new(0);

#[rustler::nif]
fn each_start(env: Env, n: i64) -> (ResourceArc<Call>, i64) {
    let (send, answers) = channel();
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    let caller: LocalPid = env.pid();
    rayon::spawn(move || {
        let mut message = OwnedEnv::new();
        let mut t = 0;
        for i in 0..n {
            let _ = message.send_and_clear(&caller, |env| (id, atoms::call(), i).encode(env));
            // The caller has gone, or its function raised.
            let Ok(v) = answers.recv() else { return };
            t += v;
        }
        let _ = message.send_and_clear(&caller, |env| (id, atoms::done(), t).encode(env));
    });
    (ResourceArc::new(Call(Mutex::new(send))), id)
}

#[rustler::nif]
fn reply(call: ResourceArc<Call>, v: i64) -> bool {
    call.0.lock().unwrap().send(v).is_ok()
}

fn steps(n: u64) -> u64 {
    let mut x = n;
    let mut steps = 0;
    while x != 1 {
        x = if x % 2 == 0 { x / 2 } else { 3 * x + 1 };
        steps += 1;
    }
    steps
}

#[rustler::nif(schedule = "DirtyCpu")]
fn one_thread(ns: Vec<u64>) -> u64 {
    ns.iter().map(|n| steps(*n)).sum()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn many_threads(ns: Vec<u64>) -> u64 {
    ns.par_iter().with_min_len(1024).map(|n| steps(*n)).sum()
}

rustler::init!("Elixir.Bench.Modes.Rust");
