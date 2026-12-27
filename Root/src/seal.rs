//! Messages that only the paired phone can read and only this computer can have made: HPKE
//! (RFC 9180) in Auth mode with P-256, HKDF-SHA256 and AES-256-GCM, which CryptoKit calls
//! `P256_SHA256_AES_GCM_256`. Each message is sealed on its own.
//!
//! HPKE doesn't notice a message that is repeated or offered as another. So `info` says which
//! kind of message it is and whose, and the associated data says about what. The phone puts
//! both together from its pairing and from what it asked, never from the message or from
//! whoever delivered it.

use crate::format::{put, Account, Asked, Bad, Word};
use crate::pairing::{Exchange, Offer, PublicKey, Reply};
use crate::PROTOCOL;
use hpke::{Deserializable, Kem as _, Serializable};

pub(crate) type Kem = hpke::kem::DhP256HkdfSha256;
pub(crate) type Kdf = hpke::kdf::HkdfSha256;
pub(crate) type Aead = hpke::aead::AesGcm256;

/// What is sealed comes in whole blocks of this size, so short commands look alike. Whoever
/// carries it still learns the number of blocks and the time.
pub const BLOCK: usize = 1024;
/// The longest sealed message: the key in front, eight blocks and the tag.
pub const MAX_SEALED: usize = 65 + 8 * BLOCK + 16;

/// The computer's own key. It proves to the phone who sealed a message.
pub struct ComputerKey(<Kem as hpke::Kem>::PrivateKey);

impl ComputerKey {
    /// A new key. It panics if the system has no random bytes.
    pub fn generate() -> ComputerKey {
        ComputerKey(Kem::gen_keypair().0)
    }

    /// The key as the pairing file keeps it.
    pub fn from_bytes(bytes: &[u8; 32]) -> Result<ComputerKey, Bad> {
        Ok(ComputerKey(Deserializable::from_bytes(bytes).map_err(|_| Bad::Unknown)?))
    }

    pub fn to_bytes(&self) -> [u8; 32] {
        self.0.to_bytes().into()
    }

    pub fn public(&self) -> PublicKey {
        PublicKey(Kem::sk_to_pk(&self.0).to_bytes().into())
    }
}

/// The kinds of message that are sealed. All go from the computer to the phone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Kind {
    Request = 1,
    /// `Started` or `NotRun`.
    Word = 2,
    Paired = 3,
}

/// The request that waits, for the phone that asked with `question`.
pub fn request(key: &ComputerKey, phone: &PublicKey, question: &[u8; 16], asked: &Asked) -> Result<Vec<u8>, Bad> {
    let r = &asked.request;
    seal(key, phone, &info(Kind::Request, &r.computer, &r.account), question, &asked.encode()?)
}

/// `Started` or `NotRun`, about the request that `asked` was about.
pub fn word(key: &ComputerKey, phone: &PublicKey, about: &crate::format::Request, word: Word) -> Result<Vec<u8>, Bad> {
    if word == Word::Paired {
        return Err(Bad::Unknown);
    }
    seal(key, phone, &info(Kind::Word, &about.computer, &about.account), &about.identity()?.0, &word.encode())
}

/// `Paired`, about this exchange.
pub fn paired(key: &ComputerKey, offer: &Offer, reply: &Reply) -> Result<Vec<u8>, Bad> {
    let exchange = Exchange::new(offer, reply);
    seal(key, &reply.read_key, &info(Kind::Paired, &offer.computer, &offer.account), &exchange.0, &Word::Paired.encode())
}

/// HPKE's `info`: version, kind, direction, computer and account.
pub(crate) fn info(kind: Kind, computer: &[u8; 16], account: &Account) -> Vec<u8> {
    let mut w = b"pteron-root-seal-v1\n".to_vec();
    w.extend([PROTOCOL, kind as u8, 1]); // 1: from the computer to the phone
    w.extend(computer);
    w.extend(account.uid.to_be_bytes());
    put(&mut w, account.name.as_bytes());
    w
}

/// The message with its length in front and zeros up to the next whole block.
pub(crate) fn pad(message: &[u8]) -> Vec<u8> {
    let mut w = Vec::new();
    put(&mut w, message);
    w.resize(w.len().next_multiple_of(BLOCK), 0);
    w
}

/// The encapsulated key, 65 bytes, then the ciphertext with its tag at the end.
fn seal(key: &ComputerKey, phone: &PublicKey, info: &[u8], about: &[u8], message: &[u8]) -> Result<Vec<u8>, Bad> {
    let phone = Deserializable::from_bytes(&phone.0).map_err(|_| Bad::Unknown)?;
    let me = hpke::OpModeS::Auth((key.0.clone(), Kem::sk_to_pk(&key.0)));
    let (front, sealed) =
        hpke::single_shot_seal::<Aead, Kdf, Kem>(&me, &phone, info, &pad(message), about).map_err(|_| Bad::Seal)?;
    Ok([front.to_bytes().as_slice(), &sealed].concat())
}
