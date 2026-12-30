//! `voxl pair`: the terminal's side of pairing. Finds the running voxl (or offers to start
//! one), has it open pairing (pair.rs) through the control channel, and passes on the code
//! the user types.

use crate::control;
use crate::devices::{clean_name, make_private_dir, Store};
use serde_json::{json, Value};
use std::io::{IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::mpsc;

/// The flags voxl is started with if it isn't running.
const START: [&str; 2] = ["--tls", "--addr=0.0.0.0"];
const DEFAULT_PORT: u16 = 6901;
/// How long Ctrl-C waits to hear from voxl whether it came in time.
const CANCEL_WITHIN: Duration = Duration::from_secs(3);
/// What the user hears if they cancel.
const CANCELLED: &str = "nothing was paired";

pub fn command(args: &[String]) -> Result<(), String> {
    if !args.is_empty() {
        return Err("voxl pair takes no arguments".into());
    }
    if !std::io::stdin().is_terminal() || !std::io::stdout().is_terminal() {
        return Err(
            "voxl pair needs an interactive terminal: someone has to type the code the other \
             device shows"
                .into(),
        );
    }
    let store = Store::open()?;
    // Pairing couldn't add to a file voxl can't use.
    store.load()?;
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?
        .block_on(run(store.dir()))
}

/// Lines typed in the terminal; read on a thread, so waiting for one stops nothing else.
struct Typed(mpsc::UnboundedReceiver<String>);

impl Typed {
    fn new() -> Self {
        let (tx, rx) = mpsc::unbounded_channel();
        std::thread::spawn(move || {
            for line in std::io::stdin().lines() {
                if line.is_err() || tx.send(line.unwrap_or_default()).is_err() {
                    break;
                }
            }
        });
        Typed(rx)
    }

    async fn ask(&mut self, question: &str) -> Result<String, String> {
        prompt(question);
        let line = self.0.recv().await.ok_or(CANCELLED)?;
        Ok(line.trim().to_string())
    }
}

fn prompt(text: &str) {
    print!("{text}");
    let _ = std::io::stdout().flush();
}

async fn run(config: &Path) -> Result<(), String> {
    let mut typed = Typed::new();
    let running = running(config).await?;
    let (entry, status) = match running.len() {
        0 => start(config, &mut typed).await?,
        1 => running.into_iter().next().expect("one"),
        _ => choose(running, &mut typed).await?,
    };
    check_ready(&status)?;
    pair(&entry, &mut typed).await
}

/// The running voxls and what they say about themselves.
async fn running(config: &Path) -> Result<Vec<(PathBuf, Value)>, String> {
    let unusable = |e: &dyn std::fmt::Display| {
        format!("can't reach the running voxl through its local control channel: {e}")
    };
    let answers = control::ask_all(config, &json!({ "cmd": "status" }))
        .await
        .map_err(|e| unusable(&e))?;
    let mut found = Vec::new();
    let mut failed = None;
    for (entry, answer) in answers {
        match answer {
            Ok(status) => found.push((entry, status)),
            Err(e) => failed = Some(unusable(&e)),
        }
    }
    match failed {
        Some(e) if found.is_empty() => Err(e),
        Some(e) => {
            eprintln!("voxl: skipping one: {e}");
            Ok(found)
        }
        None => Ok(found),
    }
}

/// The process ID an entry is named after.
fn pid(entry: &Path) -> &str {
    let name = entry.file_name().and_then(|n| n.to_str()).unwrap_or("");
    name.split('-').next().unwrap_or("")
}

async fn choose(
    mut running: Vec<(PathBuf, Value)>,
    typed: &mut Typed,
) -> Result<(PathBuf, Value), String> {
    running.sort_by_key(|(_, s)| s["port"].as_u64());
    println!("Several voxls are running:");
    for (i, (entry, s)) in running.iter().enumerate() {
        let mut line = format!("  {}. process {}", i + 1, pid(entry));
        if let Some(port) = s["port"].as_u64() {
            line = format!("  {}. port {port}, process {}", i + 1, pid(entry));
        }
        if let Some(display) = s["display"].as_str() {
            line += &format!(", display {}", clean_name(display));
        }
        if check_ready(s).is_err() {
            line += " (not ready to pair)";
        }
        println!("{line}");
    }
    loop {
        let answer = typed
            .ask(&format!("Which one? [1-{}] ", running.len()))
            .await?;
        match answer.parse::<usize>() {
            Ok(n) if (1..=running.len()).contains(&n) => return Ok(running.swap_remove(n - 1)),
            _ => {}
        }
    }
}

/// What a voxl that can't pair lacks, and how to start it again so that it can.
fn check_ready(status: &Value) -> Result<(), String> {
    if status["ok"] != true {
        return Err(
            "the running voxl is too old to pair. Stop it and start it again with this version"
                .into(),
        );
    }
    let why = match (status["tls"] == true, status["reachable"] == true) {
        (true, true) => return Ok(()),
        (false, true) => "isn't encrypted, which pairing needs",
        (true, false) => "only answers on this machine, so no other device can reach it",
        (false, false) => "isn't encrypted, which pairing needs, and only answers on this machine",
    };
    let flags = status["restart"].as_array().cloned().unwrap_or_default();
    let mut words = invocation();
    words.extend(flags.iter().filter_map(|f| f.as_str()).map(Into::into));
    let command: Vec<String> = words.iter().map(|w| quote(w)).collect();
    Err(format!(
        "the running voxl {why}. Stop it, start it again with this command, then run voxl pair:\n\n  {}\n",
        command.join(" ")
    ))
}

/// A word as the shell takes it.
fn quote(word: &str) -> String {
    let plain = |c: char| c.is_ascii_alphanumeric() || "-_=./:,@+".contains(c);
    if !word.is_empty() && word.chars().all(plain) {
        word.into()
    } else if cfg!(windows) {
        format!("\"{word}\"")
    } else {
        format!("'{}'", word.replace('\'', r"'\''"))
    }
}

/// How voxl was run, without `pair`: `voxl`, or `tembo voxl` where it's embedded.
fn invocation() -> Vec<String> {
    let mut words: Vec<String> = std::env::args_os()
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    words.pop();
    if words.is_empty() {
        words.push("voxl".into());
    }
    words
}

/// Offers to start voxl, and waits until it can be reached.
async fn start(config: &Path, typed: &mut Typed) -> Result<(PathBuf, Value), String> {
    if std::net::TcpStream::connect_timeout(
        &([127, 0, 0, 1], DEFAULT_PORT).into(),
        Duration::from_secs(1),
    )
    .is_ok()
    {
        return Err(format!(
            "no voxl answers on its local control channel in {}, but something is listening on \
             port {DEFAULT_PORT}. If that's voxl, it runs as another user, with another \
             VOXL_TLS_DIR, is too old to pair, or couldn't open the channel (its log says why)",
            config.display()
        ));
    }
    let answer = typed
        .ask(&format!(
            "voxl isn't running. Start it, encrypted and reachable from your network ({})? [y/N] ",
            START.join(" ")
        ))
        .await?;
    if !matches!(answer.to_ascii_lowercase().as_str(), "y" | "yes") {
        return Err(CANCELLED.into());
    }

    let failed = |e: String| format!("starting voxl: {e}");
    make_private_dir(config).map_err(|e| failed(e.to_string()))?;
    let log_path = config.join("voxl.log");
    let log = new_log(&log_path).map_err(|e| failed(format!("{}: {e}", log_path.display())))?;
    let mut command =
        std::process::Command::new(std::env::current_exe().map_err(|e| failed(e.to_string()))?);
    command
        .args(&invocation()[1..])
        .args(START)
        .stdin(Stdio::null())
        .stdout(log.try_clone().map_err(|e| failed(e.to_string()))?)
        .stderr(log);
    // voxl prints a password it makes up, which mustn't end up in the log.
    let has_password = ["VOXL_PASSWORD", "SELKIES_BASIC_AUTH_PASSWORD"]
        .iter()
        .any(|v| std::env::var_os(v).is_some_and(|p| !p.is_empty()));
    if !has_password {
        command.env("VOXL_PASSWORD", crate::login::random_password());
    }
    // So Ctrl-C here, or closing this terminal, doesn't end it too.
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(&mut command, 0);
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(
        &mut command,
        // DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP
        0x8 | 0x200,
    );
    let mut child = command.spawn().map_err(|e| failed(e.to_string()))?;
    let id = child.id().to_string();
    let end = Instant::now() + Duration::from_secs(30);
    loop {
        if let Ok(Some(_)) = child.try_wait() {
            let log = std::fs::read_to_string(&log_path).unwrap_or_default();
            let last: Vec<&str> = log.trim_end().lines().rev().take(5).collect();
            let last: Vec<&str> = last.into_iter().rev().collect();
            return Err(failed(format!("it stopped:\n{}", last.join("\n"))));
        }
        if let Some(found) = running(config)
            .await
            .unwrap_or_default()
            .into_iter()
            .find(|(entry, _)| pid(entry) == id)
        {
            println!(
                "Started voxl in the background (process {id}, log in {}).",
                log_path.display()
            );
            if !has_password {
                println!("To use it from a browser too, start it yourself with VOXL_PASSWORD set.");
            }
            println!();
            return Ok(found);
        }
        if Instant::now() > end {
            return Err(failed(format!(
                "process {id} runs but doesn't answer on its local control channel; see {}",
                log_path.display()
            )));
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// A new log file only this user can read, in place of the last one.
fn new_log(path: &Path) -> std::io::Result<std::fs::File> {
    match std::fs::remove_file(path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
        _ => {}
    }
    crate::tls::create_private(path)
}

/// The six digits in what was typed, however they're spaced.
fn digits(typed: &str) -> Option<String> {
    let code: String = typed
        .chars()
        .filter(|c| !c.is_whitespace() && *c != '-')
        .collect();
    (code.len() == 6 && code.bytes().all(|b| b.is_ascii_digit())).then_some(code)
}

/// Opens pairing on the voxl behind `entry` and sees it through.
async fn pair(entry: &Path, typed: &mut Typed) -> Result<(), String> {
    // Listens from the first await on, so from before anyone is told that pairing is open.
    let mut interrupt = tokio::spawn(tokio::signal::ctrl_c());
    let (opened, conn) = control::ask(entry, &json!({ "cmd": "pair" }))
        .await
        .map_err(|e| format!("can't reach voxl through its local control channel: {e}"))?
        .ok_or("voxl has just stopped")?;
    if opened["ok"] != true {
        let why = opened["error"].as_str().unwrap_or("voxl refused");
        return Err(why.into());
    }
    let name = opened["name"].as_str().unwrap_or("voxl");
    println!(
        "Ready to pair \"{name}\" for {}.",
        duration(
            opened["seconds"]
                .as_u64()
                .unwrap_or(crate::pair::OPEN_FOR.as_secs())
        )
    );
    println!("In voxl on your Mac, click Pair next to \"{name}\".");
    let addresses: Vec<&str> = opened["addresses"]
        .as_array()
        .map(|a| a.iter().filter_map(|v| v.as_str()).collect())
        .unwrap_or_default();
    if let Some(why) = opened["not_announced"].as_str() {
        println!("It won't be listed there, as announcing it failed ({why}).");
    }
    if !addresses.is_empty() {
        println!(
            "If it isn't listed, use its address: {}",
            addresses.join(" or ")
        );
    }
    if opened["login"] == false {
        println!(
            "Note: this voxl's login is off, so anyone who can reach it can use it, paired or not."
        );
    }

    let (read, mut write) = tokio::io::split(conn);
    let mut events = BufReader::new(read).lines();
    // The request being asked about.
    let mut asking: Option<u64> = None;
    // A code was sent, and voxl hasn't said that it led nowhere: this may end as paired.
    let mut may_pair = false;
    let question = "Enter the code shown on it: ";
    loop {
        let line = tokio::select! {
            line = events.next_line() => line,
            // Ctrl-C, or Ctrl-D below.
            _ = &mut interrupt => return cancel(write, events, may_pair).await,
            line = typed.0.recv() => {
                let Some(line) = line else {
                    return cancel(write, events, may_pair).await;
                };
                // Typed while nothing was asked.
                let Some(request) = asking else { continue };
                let answer = if line.trim().is_empty() {
                    println!("Refused. Waiting for another request.");
                    json!({ "request": request })
                } else if let Some(code) = digits(&line) {
                    may_pair = true;
                    json!({ "request": request, "code": code })
                } else {
                    prompt("The code has 6 digits. Enter it, or nothing to refuse: ");
                    continue;
                };
                asking = None;
                // If this fails, so does reading the next event.
                let _ = send(&mut write, &answer).await;
                continue;
            }
        };
        let event = parse(line);
        // Not on the line of a prompt nobody answered.
        if asking.take().is_some() {
            println!();
        }
        let why = event["why"].as_str().unwrap_or_default();
        match event["event"].as_str() {
            Some("request") => {
                may_pair = false;
                asking = event["request"].as_u64();
                let name = clean_name(event["name"].as_str().unwrap_or_default());
                println!("\n\"{name}\" wants to pair.");
                prompt(question);
            }
            Some("gone") => {
                may_pair = false;
                println!("That request is over: {why}. To try again, click Pair on it.")
            }
            Some("wrong") => {
                may_pair = false;
                match event["left"].as_u64() {
                    Some(0) => println!("That's not the code."),
                    left => println!(
                        "That's not the code. To try again, click Pair on it ({} left).",
                        left.unwrap_or_default()
                    ),
                }
            }
            Some("paired") => {
                println!("\nPaired.");
                return Ok(());
            }
            Some("closed") => {
                return Err(format!(
                    "pairing has ended: {why}. Nothing was paired; run voxl pair to try again"
                ))
            }
            Some("unconfirmed") => return Err(unconfirmed(why)),
            None => return Err(lost(may_pair)),
            _ => {}
        }
    }
}

type Events = tokio::io::Lines<BufReader<tokio::io::ReadHalf<control::Client>>>;

/// An event, or nothing if the connection is gone.
fn parse(line: std::io::Result<Option<String>>) -> Value {
    let line = line.ok().flatten().unwrap_or_default();
    serde_json::from_str(&line).unwrap_or_default()
}

async fn send(
    write: &mut tokio::io::WriteHalf<control::Client>,
    line: &Value,
) -> std::io::Result<()> {
    write.write_all(format!("{line}\n").as_bytes()).await?;
    write.flush().await
}

/// What to say if voxl went away without saying how pairing ended.
fn lost(may_pair: bool) -> String {
    let why = "lost the connection to voxl";
    if may_pair {
        unconfirmed(why)
    } else {
        format!("{why}; {CANCELLED}")
    }
}

/// For when a key may work although pairing didn't finish.
fn unconfirmed(why: &str) -> String {
    format!(
        "{why}. It's unconfirmed whether the device was paired, so don't click Done on it. Run \
         voxl devices: if it's listed there, remove it with voxl devices remove. If not, it can \
         still turn up until voxl pair opens again, so look once more then"
    )
}

/// Cancels, and says how pairing really ended: the key may just have taken effect.
async fn cancel(
    mut write: tokio::io::WriteHalf<control::Client>,
    mut events: Events,
    may_pair: bool,
) -> Result<(), String> {
    println!();
    let ending = async {
        send(&mut write, &json!({ "cancel": true })).await.ok()?;
        loop {
            let event = parse(events.next_line().await);
            match event["event"].as_str()? {
                "paired" | "closed" | "unconfirmed" => return Some(event),
                // Sent before voxl heard of it.
                _ => {}
            }
        }
    };
    let ending = tokio::time::timeout(CANCEL_WITHIN, ending).await;
    let event = match ending {
        Ok(Some(event)) => event,
        Ok(None) => return Err(lost(may_pair)),
        Err(_) if may_pair => return Err(unconfirmed("voxl didn't say in time how pairing ended")),
        Err(_) => return Err(CANCELLED.into()),
    };
    match event["event"].as_str() {
        Some("paired") => {
            println!(
                "Paired. That was too late to cancel. To undo it: voxl devices remove {}",
                event["id"].as_str().unwrap_or("<name>")
            );
            Ok(())
        }
        Some("unconfirmed") => Err(unconfirmed(event["why"].as_str().unwrap_or_default())),
        _ => Err(CANCELLED.into()),
    }
}

/// `5 minutes`, `90 seconds`
fn duration(seconds: u64) -> String {
    let (n, unit) = match seconds {
        s if s >= 60 && s % 60 == 0 => (s / 60, "minute"),
        s => (s, "second"),
    };
    format!("{n} {unit}{}", if n == 1 { "" } else { "s" })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codes_are_taken_however_they_are_spaced() {
        for typed in ["482913", " 482 913 ", "482-913"] {
            assert_eq!(digits(typed).as_deref(), Some("482913"));
        }
        for typed in ["48291", "4829133", "48291a", "٤٨٢٩١٣", ""] {
            assert_eq!(digits(typed), None);
        }
    }
}
