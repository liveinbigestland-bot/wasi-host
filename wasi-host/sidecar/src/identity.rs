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
    /// Load identity from seed file, auto-generating if missing.
    /// Auto-generation ensures first-boot works without manual key provisioning.
    pub fn load(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref();
        let bytes = match fs::read(path) {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                // Auto-generate: Keypair::generate_ed25519() internally uses rand,
                // but extracting the 32-byte raw seed is tricky. Instead just
                // store new random bytes via OsRng — but we don't have rand dep.
                // Use std::os::unix::fs or std::fs read from /dev/urandom fallback.
                // Simplest: generate a new keypair and use its raw secret key bytes.
                let kp = Keypair::generate_ed25519();
                // ed25519 keypair stores 32-byte secret seed + 32-byte public key
                let seed_bytes: [u8; 32] = kp
                    .try_into_ed25519()
                    .expect("generated Ed25519 keypair")
                    .to_bytes()[..32] // first 32 bytes = raw seed
                    .try_into()
                    .unwrap();
                // Ensure parent dir exists
                if let Some(parent) = path.parent() {
                    if !parent.as_os_str().is_empty() {
                        let _ = fs::create_dir_all(parent);
                    }
                }
                fs::write(path, &seed_bytes)
                    .with_context(|| format!("write new Ed25519 identity {}", path.display()))?;
                tracing::info!(path = %path.display(), "generated new Ed25519 identity");
                seed_bytes.to_vec()
            }
            Err(e) => {
                return Err(e)
                    .with_context(|| format!("read Ed25519 identity {}", path.display()))?;
            }
        };
        Self::from_seed(&bytes)
    }

    pub fn from_seed(bytes: &[u8]) -> Result<Self> {
        if bytes.len() != 32 {
            bail!("Ed25519 key file must contain exactly 32 raw seed bytes");
        }
        let mut seed = [0_u8; 32];
        seed.copy_from_slice(bytes);
        let keypair =
            Keypair::ed25519_from_bytes(&mut seed).context("invalid Ed25519 secret seed")?;
        let public = keypair
            .public()
            .try_into_ed25519()
            .expect("Ed25519 keypair has an Ed25519 public key");
        let public_bytes = public.to_bytes();
        Ok(Self {
            keypair,
            public_key_hex: hex::encode(public_bytes),
            management_id: management_id_from_public_bytes(&public_bytes),
        })
    }
}

pub fn management_id_from_public_bytes(public_key: &[u8; 32]) -> String {
    let digest = Sha256::digest(public_key);
    hex::encode(&digest[..20])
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
