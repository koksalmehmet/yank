// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Recording from the microphone or from the sound the computer plays, through `parec`, which PulseAudio and
//! PipeWire both provide. The audio arrives as 16 kHz mono floats, the form the speech engine takes.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::thread::JoinHandle;

pub const SAMPLE_RATE: u32 = 16_000;
const RECORDER: &str = "parec";
const MISSING_RECORDER: &str = "Recording needs parec, from the pulseaudio-utils package";
const BYTES_PER_SAMPLE: usize = 4;
const READ_BYTES: usize = 8_192;
const LATENCY_MILLIS: &str = "50";
const WAV_HEADER_BYTES: u32 = 44;
const WAV_PCM_FORMAT: u16 = 1;
const WAV_BITS: u16 = 16;
const WAV_CHANNELS: u16 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    Microphone,
    /// What the computer is playing, such as the other side of a call.
    SystemSound,
}

/// Whether this computer has what recording needs.
pub fn is_available() -> bool {
    std::env::var_os("PATH").is_some_and(|path| std::env::split_paths(&path).any(|dir| dir.join(RECORDER).is_file()))
}

/// A running recording. The samples go to the callback as they arrive, on a thread of its own.
pub struct Recording {
    child: Child,
    reader: Option<JoinHandle<()>>,
}

impl Recording {
    pub fn start(source: Source, mut on_samples: impl FnMut(&[f32]) + Send + 'static) -> Result<Self, String> {
        let mut command = Command::new(RECORDER);
        command
            .args(["--raw", "--format=float32le", "--channels=1"])
            .arg(format!("--rate={SAMPLE_RATE}"))
            .arg(format!("--latency-msec={LATENCY_MILLIS}"));
        if source == Source::SystemSound {
            command.arg("--device=@DEFAULT_MONITOR@");
        }
        let mut child = command
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|err| {
                eprintln!("yank: could not start {RECORDER}: {err}");
                if err.kind() == std::io::ErrorKind::NotFound {
                    MISSING_RECORDER.to_string()
                } else {
                    "Could not start recording".to_string()
                }
            })?;
        let Some(mut stdout) = child.stdout.take() else {
            return Err("Could not start recording".to_string());
        };
        let reader = std::thread::Builder::new()
            .name("yank-audio".to_string())
            .spawn(move || {
                let mut buffer = [0u8; READ_BYTES];
                // Bytes of a sample that a read ended in the middle of.
                let mut carry: Vec<u8> = Vec::new();
                loop {
                    let read = match stdout.read(&mut buffer) {
                        Ok(0) => return,
                        Ok(read) => read,
                        Err(err) => {
                            eprintln!("yank: the recording stopped: {err}");
                            return;
                        }
                    };
                    carry.extend_from_slice(&buffer[..read]);
                    let whole = carry.len() - carry.len() % BYTES_PER_SAMPLE;
                    let samples: Vec<f32> = carry[..whole]
                        .chunks_exact(BYTES_PER_SAMPLE)
                        .map(|bytes| f32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
                        .collect();
                    carry.drain(..whole);
                    on_samples(&samples);
                }
            })
            .map_err(|err| {
                eprintln!("yank: could not start the recording thread: {err}");
                "Could not start recording".to_string()
            })?;
        Ok(Self {
            child,
            reader: Some(reader),
        })
    }

    /// Ends the recording. Every sample read before this returns has gone to the callback.
    pub fn stop(mut self) {
        if let Err(err) = self.child.kill() {
            eprintln!("yank: could not stop {RECORDER}: {err}");
        }
        if let Err(err) = self.child.wait() {
            eprintln!("yank: {RECORDER} did not end cleanly: {err}");
        }
        if let Some(reader) = self.reader.take()
            && reader.join().is_err()
        {
            eprintln!("yank: the recording thread failed");
        }
    }
}

fn pcm16(samples: &[f32]) -> Vec<u8> {
    samples
        .iter()
        .flat_map(|sample| ((sample.clamp(-1.0, 1.0) * f32::from(i16::MAX)) as i16).to_le_bytes())
        .collect()
}

fn wav_header(data_bytes: u32) -> Vec<u8> {
    let byte_rate = SAMPLE_RATE * u32::from(WAV_CHANNELS) * u32::from(WAV_BITS) / 8;
    let block_align = WAV_CHANNELS * WAV_BITS / 8;
    let mut header = Vec::with_capacity(WAV_HEADER_BYTES as usize);
    header.extend_from_slice(b"RIFF");
    header.extend_from_slice(&(WAV_HEADER_BYTES - 8).saturating_add(data_bytes).to_le_bytes());
    header.extend_from_slice(b"WAVEfmt ");
    header.extend_from_slice(&16u32.to_le_bytes());
    header.extend_from_slice(&WAV_PCM_FORMAT.to_le_bytes());
    header.extend_from_slice(&WAV_CHANNELS.to_le_bytes());
    header.extend_from_slice(&SAMPLE_RATE.to_le_bytes());
    header.extend_from_slice(&byte_rate.to_le_bytes());
    header.extend_from_slice(&block_align.to_le_bytes());
    header.extend_from_slice(&WAV_BITS.to_le_bytes());
    header.extend_from_slice(b"data");
    header.extend_from_slice(&data_bytes.to_le_bytes());
    header
}

pub fn wav_bytes(samples: &[f32]) -> Vec<u8> {
    let data = pcm16(samples);
    let mut file = wav_header(u32::try_from(data.len()).unwrap_or(u32::MAX));
    file.extend_from_slice(&data);
    file
}

/// Writes samples to a 16-bit WAV file, so that a recording stays on this computer in a form any player opens.
pub struct WavWriter {
    file: File,
    data_bytes: u32,
}

impl WavWriter {
    pub fn create(path: &Path) -> std::io::Result<Self> {
        let mut file = File::create(path)?;
        file.write_all(&[0u8; WAV_HEADER_BYTES as usize])?;
        Ok(Self { file, data_bytes: 0 })
    }

    pub fn write(&mut self, samples: &[f32]) -> std::io::Result<()> {
        let bytes = pcm16(samples);
        self.file.write_all(&bytes)?;
        self.data_bytes = self.data_bytes.saturating_add(bytes.len() as u32);
        Ok(())
    }

    /// Writes the header, now that the length is known.
    pub fn finish(mut self) -> std::io::Result<()> {
        self.file.seek(SeekFrom::Start(0))?;
        let header = wav_header(self.data_bytes);
        self.file.write_all(&header)?;
        self.file.flush()
    }
}

/// Reads a WAV file this module wrote back into samples.
pub fn read_wav(path: &Path) -> std::io::Result<Vec<f32>> {
    let bytes = std::fs::read(path)?;
    let data = bytes.get(WAV_HEADER_BYTES as usize..).unwrap_or_default();
    Ok(data
        .chunks_exact(2)
        .map(|pair| f32::from(i16::from_le_bytes([pair[0], pair[1]])) / f32::from(i16::MAX))
        .collect())
}
