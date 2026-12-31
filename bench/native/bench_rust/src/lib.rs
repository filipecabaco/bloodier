#[derive(rustler::NifMap)]
struct Point {
    x: f64,
    y: f64,
}

#[rustler::nif]
fn add(a: i64, b: i64) -> i64 {
    a + b
}

#[rustler::nif]
fn sum(xs: rustler::ListIterator) -> rustler::NifResult<f64> {
    let mut t = 0.0;
    for x in xs {
        t += x.decode::<f64>()?;
    }
    Ok(t)
}

#[rustler::nif]
fn xor(b: rustler::Binary) -> u8 {
    b.iter().fold(0, |t, x| t ^ x)
}

#[rustler::nif]
fn scale(ps: Vec<Point>, k: f64) -> Vec<Point> {
    ps.iter().map(|p| Point { x: p.x * k, y: p.y * k }).collect()
}

#[rustler::nif]
fn collatz(limit: u64) -> u64 {
    let mut best = 0u64;
    for n in 1..=limit {
        let mut x = n;
        let mut steps = 0u64;
        while x != 1 {
            x = if x % 2 == 0 { x / 2 } else { 3 * x + 1 };
            steps += 1;
        }
        best = best.max(steps);
    }
    best
}

#[rustler::nif]
fn words(text: rustler::Binary) -> rustler::NifResult<Vec<rustler::Binary>> {
    // Parts that share the memory of the text, which is faster than a copy of each.
    let s = std::str::from_utf8(text.as_slice()).map_err(|_| rustler::Error::BadArg)?;
    let from = s.as_ptr() as usize;
    s.split(' ')
        .map(|w| text.make_subbinary(w.as_ptr() as usize - from, w.len()))
        .collect()
}

#[rustler::nif]
fn upcase<'a>(env: rustler::Env<'a>, text: rustler::Binary) -> rustler::Binary<'a> {
    let mut out = rustler::NewBinary::new(env, text.len());
    for (o, b) in out.as_mut_slice().iter_mut().zip(text.iter()) {
        *o = b.to_ascii_uppercase();
    }
    out.into()
}

#[rustler::nif]
fn join(parts: Vec<&str>) -> String {
    parts.join(",")
}

#[rustler::nif]
fn frequencies(words: Vec<&str>) -> std::collections::HashMap<&str, u64> {
    let mut out = std::collections::HashMap::new();
    for w in words {
        *out.entry(w).or_insert(0) += 1;
    }
    out
}

#[rustler::nif]
fn count(pattern: &str, text: rustler::Binary) -> Result<u64, String> {
    let re = regex::bytes::Regex::new(pattern).map_err(|e| e.to_string())?;
    Ok(re.find_iter(text.as_slice()).count() as u64)
}

struct Re(regex::bytes::Regex);
#[rustler::resource_impl]
impl rustler::Resource for Re {}

#[rustler::nif]
fn compile(pattern: &str) -> Result<rustler::ResourceArc<Re>, String> {
    let re = regex::bytes::Regex::new(pattern).map_err(|e| e.to_string())?;
    Ok(rustler::ResourceArc::new(Re(re)))
}

#[rustler::nif]
fn matches(re: rustler::ResourceArc<Re>, text: rustler::Binary) -> u64 {
    re.0.find_iter(text.as_slice()).count() as u64
}

struct Table(std::collections::HashMap<String, u64>);
#[rustler::resource_impl]
impl rustler::Resource for Table {}

#[rustler::nif]
fn table(words: Vec<String>) -> rustler::ResourceArc<Table> {
    rustler::ResourceArc::new(Table(words.into_iter().zip(0..).collect()))
}

#[rustler::nif]
fn lookup(table: rustler::ResourceArc<Table>, word: &str) -> Option<u64> {
    table.0.get(word).copied()
}

struct Counter(std::sync::Mutex<i64>);
#[rustler::resource_impl]
impl rustler::Resource for Counter {}

#[rustler::nif]
fn counter() -> rustler::ResourceArc<Counter> {
    rustler::ResourceArc::new(Counter(std::sync::Mutex::new(0)))
}

#[rustler::nif]
fn bump(counter: rustler::ResourceArc<Counter>, by: i64) -> i64 {
    let mut n = counter.0.lock().unwrap();
    *n += by;
    *n
}

rustler::init!("Elixir.Bench.WithRust");
