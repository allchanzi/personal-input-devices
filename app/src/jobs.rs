//! Long-running commands (git push, gh download, esphome upload…) as jobs whose output
//! streams to the browser over server-sent events.

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use serde::Serialize;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;
use tokio::sync::broadcast;

#[derive(Clone, Debug, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum JobEvent {
    Line { text: String },
    Done { ok: bool, code: Option<i32> },
}

pub struct Job {
    pub title: String,
    pub lines: Vec<String>,
    pub done: Option<bool>,
    pub tx: broadcast::Sender<JobEvent>,
}

#[derive(Clone)]
pub struct Step {
    pub program: String,
    pub args: Vec<String>,
    pub cwd: PathBuf,
}

impl Step {
    pub fn new(cwd: impl Into<PathBuf>, program: &str, args: &[&str]) -> Self {
        Step { program: program.into(), args: args.iter().map(|s| s.to_string()).collect(), cwd: cwd.into() }
    }
}

#[derive(Clone, Default)]
pub struct Jobs {
    next: Arc<AtomicU64>,
    jobs: Arc<Mutex<HashMap<u64, Arc<Mutex<Job>>>>>,
}

impl Jobs {
    pub fn get(&self, id: u64) -> Option<Arc<Mutex<Job>>> {
        self.jobs.lock().unwrap().get(&id).cloned()
    }

    /// Runs the steps in order and stops at the first failure.
    pub fn spawn(&self, title: &str, steps: Vec<Step>) -> u64 {
        let id = self.next.fetch_add(1, Ordering::SeqCst) + 1;
        let (tx, _) = broadcast::channel(1024);
        let job = Arc::new(Mutex::new(Job { title: title.into(), lines: vec![], done: None, tx }));
        self.jobs.lock().unwrap().insert(id, job.clone());

        tokio::spawn(async move {
            let mut ok = true;
            let mut last_code = None;
            for step in steps {
                push(&job, format!("$ {} {}", step.program, step.args.join(" ")));
                match run_step(&job, &step).await {
                    Ok(code) => {
                        last_code = code;
                        if code != Some(0) {
                            push(&job, format!("exited with {}", code.map(|c| c.to_string()).unwrap_or("signal".into())));
                            ok = false;
                            break;
                        }
                    }
                    Err(e) => {
                        push(&job, format!("failed to start: {e}"));
                        ok = false;
                        break;
                    }
                }
            }
            let mut j = job.lock().unwrap();
            j.done = Some(ok);
            let _ = j.tx.send(JobEvent::Done { ok, code: last_code });
        });
        id
    }
}

pub fn push(job: &Arc<Mutex<Job>>, text: String) {
    let mut j = job.lock().unwrap();
    j.lines.push(text.clone());
    let _ = j.tx.send(JobEvent::Line { text });
}

async fn run_step(job: &Arc<Mutex<Job>>, step: &Step) -> std::io::Result<Option<i32>> {
    let mut child = Command::new(&step.program)
        .args(&step.args)
        .current_dir(&step.cwd)
        .env("PATH", crate::tool_path())
        .env("NO_COLOR", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    let out = BufReader::new(child.stdout.take().unwrap());
    let err = BufReader::new(child.stderr.take().unwrap());
    let (j1, j2) = (job.clone(), job.clone());
    let a = tokio::spawn(async move {
        let mut l = out.lines();
        while let Ok(Some(line)) = l.next_line().await { push(&j1, line) }
    });
    let b = tokio::spawn(async move {
        let mut l = err.lines();
        while let Ok(Some(line)) = l.next_line().await { push(&j2, line) }
    });
    let status = child.wait().await?;
    let _ = a.await;
    let _ = b.await;
    Ok(status.code())
}
