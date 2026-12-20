//! Shared, device-independent audio and wire processing. C ABI adapters bound
//! foreign pointers to the lifetime of each call; algorithm code is safe Rust.

mod loopback;
mod resampler;
mod wire;
mod worker;

mod timeline;

mod engine;

#[cfg(test)]
mod beta_tests;
