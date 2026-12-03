//! 算两个固定 Ed25519 seed 的 PeerId，用于联调 config bootstrap。
//!
//! Usage: cargo run --example calc_peers --release --locked
use libp2p::identity::Keypair;

fn seed(which: u8) -> [u8; 32] {
    let mut s = [0u8; 32];
    s[0] = which;
    s
}

fn main() {
    for (label, bytes) in [("seed", seed(1)), ("node", seed(2))] {
        let mut s = bytes;
        let kp = Keypair::ed25519_from_bytes(&mut s).expect("ed25519");
        let peer = kp.public().to_peer_id();
        println!("{label}: peer_id = {peer}");
        println!("{label}: seed_hex = {}", hex::encode(bytes));
    }
}
