use std::fs;
use std::path::Path;

use anyhow::{Context, Result, bail};
use libp2p::identity::Keypair;
use sha2::{Digest, Sha256};

#[derive(Clone)]
pub struct Identity {
    pub keypair: Keypair,
    pub public_key_hex: String,
    pub management_id: String,
}

impl Identity {
    pub fn load(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref();
        let bytes = fs::read(path)
            .with_context(|| format!("read Ed25519 identity {}", path.display()))?;
        Self::from_seed(&bytes)
    }

    pub fn from_seed(bytes: &[u8]) -> Result<Self> {
        if bytes.len() != 32 {
            bail!("Ed25519 key file must contain exactly 32 raw seed bytes");
        }
        let mut seed = [0_u8; 32];
        seed.copy_from_slice(bytes);
        let keypair = Keypair::ed25519_from_bytes(&mut seed)
            .context("invalid Ed25519 secret seed")?;
        let public = keypair
            .public()
            .try_into_ed25519()
            .expect("Ed25519 keypair has an Ed25519 public key");
        let public_bytes = public.to_bytes();
        let digest = Sha256::digest(public_bytes);
        Ok(Self {
            keypair,
            public_key_hex: hex::encode(public_bytes),
            management_id: hex::encode(&digest[..20]),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn raw_seed_has_stable_peer_and_management_identity() {
        let seed: Vec<u8> = (0_u8..32).collect();
        let first = Identity::from_seed(&seed).unwrap();
        let second = Identity::from_seed(&seed).unwrap();
        assert_eq!(
            first.keypair.public().to_peer_id(),
            second.keypair.public().to_peer_id()
        );
        assert_eq!(first.public_key_hex, second.public_key_hex);
        assert_eq!(first.management_id, second.management_id);
        assert_eq!(first.public_key_hex.len(), 64);
        assert_eq!(first.management_id.len(), 40);
        assert!(first.management_id.bytes().all(|b| b.is_ascii_hexdigit()));
    }

    #[test]
    fn rejects_non_raw_seed_files() {
        assert!(Identity::from_seed(&[0; 31]).is_err());
        assert!(Identity::from_seed(&[0; 64]).is_err());
    }
}
