pub mod app;
mod commands;
mod fuzz;
mod messages;
mod pairs;
mod sealing;
mod serving;

use crate::format::{Account, Request};
use crate::pairing::PublicKey;
use ring::signature::{EcdsaKeyPair, KeyPair, ECDSA_P256_SHA256_FIXED_SIGNING};

fn unhex(hex: &str) -> Vec<u8> {
    (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap()).collect()
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn count<const N: usize>(from: u8) -> [u8; N] {
    std::array::from_fn(|i| from + i as u8)
}

fn request() -> Request {
    Request {
        program_version: [1, 2, 3],
        surroundings: 1,
        computer: count(0),
        account: Account { uid: 1000, name: "sam".into() },
        id: count(32),
        file: "/usr/bin/apt-get".into(),
        arguments: ["apt-get", "install", "-y", "ripgrep"].map(String::from).to_vec(),
    }
}

/// A software key in place of the phone's, and its public half.
fn phone() -> (EcdsaKeyPair, PublicKey) {
    let random = ring::rand::SystemRandom::new();
    let made = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &random).unwrap();
    let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, made.as_ref(), &random).unwrap();
    let key = PublicKey(pair.public_key().as_ref().try_into().unwrap());
    (pair, key)
}

fn sign(pair: &EcdsaKeyPair, message: &[u8]) -> [u8; 64] {
    pair.sign(&ring::rand::SystemRandom::new(), message).unwrap().as_ref().try_into().unwrap()
}
