// The functions of Bench.Modes.Port, as a program behind a port opened with `packet: 4`.
use eetf::{Atom, FixInteger, Term, Tuple};
use std::io::{Read, Result, Write};

fn read(from: &mut impl Read) -> Result<Term> {
    let mut head = [0; 4];
    from.read_exact(&mut head)?;
    let mut body = vec![0; u32::from_be_bytes(head) as usize];
    from.read_exact(&mut body)?;
    Ok(Term::decode(&body[..]).expect("a term"))
}

fn write(to: &mut impl Write, tag: &str, value: i64) -> Result<()> {
    let value = Term::from(eetf::BigInteger::from(value));
    let term = Term::from(Tuple::from(vec![Term::from(Atom::from(tag)), value]));
    let mut frame = vec![0; 4];
    term.encode(&mut frame).expect("a term");
    let size = (frame.len() - 4) as u32;
    frame[..4].copy_from_slice(&size.to_be_bytes());
    to.write_all(&frame)?;
    to.flush()
}

fn int(t: &Term) -> i64 {
    match t {
        Term::FixInteger(FixInteger { value }) => i64::from(*value),
        Term::BigInteger(b) => i64::try_from(&b.value).expect("64 bits"),
        _ => panic!("not an integer"),
    }
}

fn main() -> Result<()> {
    let (mut from, mut to) = (std::io::stdin().lock(), std::io::stdout().lock());
    // At the end of the input the VM has gone.
    while let Ok(Term::Tuple(Tuple { elements })) = read(&mut from) {
        let Term::Atom(name) = &elements[0] else { panic!("no name") };
        let v = match (name.name.as_str(), &elements[1..]) {
            ("add", [a, b]) => int(a) + int(b),
            ("size", [Term::Binary(b)]) => b.bytes.len() as i64,
            ("each", [n]) => {
                let mut t = 0;
                for i in 0..int(n) {
                    write(&mut to, "call", i)?;
                    t += int(&read(&mut from)?);
                }
                t
            }
            _ => panic!("no such function"),
        };
        write(&mut to, "ok", v)?;
    }
    Ok(())
}
