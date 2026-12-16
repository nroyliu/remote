use crate::mailer::SmtpConfig;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use rand::Rng;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

pub fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub fn random_hex(bytes_len: usize) -> String {
    let mut rng = rand::thread_rng();
    let mut buf = vec![0u8; bytes_len];
    rng.fill(&mut buf[..]);
    hex_encode(&buf)
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

fn hex_decode(s: &str) -> Option<Vec<u8>> {
    if s.len() % 2 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    let bytes = s.as_bytes();
    for i in (0..bytes.len()).step_by(2) {
        let hi = (bytes[i] as char).to_digit(16)? as u8;
        let lo = (bytes[i + 1] as char).to_digit(16)? as u8;
        out.push((hi << 4) | lo);
    }
    Some(out)
}

pub fn sha256_hex(input: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(input.as_bytes());
    hex_encode(&hasher.finalize())
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// RFC 2104 HMAC-SHA256 using pure-Rust sha2.
fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    const BLOCK_SIZE: usize = 64;
    let mut k_block = [0u8; BLOCK_SIZE];
    if key.len() > BLOCK_SIZE {
        let digest = Sha256::digest(key);
        k_block[..32].copy_from_slice(&digest);
    } else {
        k_block[..key.len()].copy_from_slice(key);
    }

    let mut ipad = [0x36u8; BLOCK_SIZE];
    let mut opad = [0x5cu8; BLOCK_SIZE];
    for i in 0..BLOCK_SIZE {
        ipad[i] ^= k_block[i];
        opad[i] ^= k_block[i];
    }

    let mut inner = Sha256::new();
    inner.update(ipad);
    inner.update(data);
    let inner_hash = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(opad);
    outer.update(inner_hash);
    let out = outer.finalize();
    let mut res = [0u8; 32];
    res.copy_from_slice(&out);
    res
}

/// RFC 2898 PBKDF2-HMAC-SHA256 (single 32-byte block).
fn pbkdf2_hmac_sha256(password: &[u8], salt: &[u8], iterations: u32) -> [u8; 32] {
    let mut salt_block = Vec::with_capacity(salt.len() + 4);
    salt_block.extend_from_slice(salt);
    salt_block.extend_from_slice(&1u32.to_be_bytes());

    let mut u = hmac_sha256(password, &salt_block);
    let mut out = u;
    for _ in 1..iterations {
        u = hmac_sha256(password, &u);
        for i in 0..32 {
            out[i] ^= u[i];
        }
    }
    out
}

const PBKDF2_ITERS: u32 = 80_000;

pub fn hash_password(password: &str) -> String {
    let salt = random_hex(16);
    let dk = pbkdf2_hmac_sha256(password.as_bytes(), salt.as_bytes(), PBKDF2_ITERS);
    format!("pbkdf2${PBKDF2_ITERS}${salt}${}", hex_encode(&dk))
}

pub fn verify_password(password: &str, stored: &str) -> bool {
    let parts: Vec<&str> = stored.split('$').collect();
    if parts.len() != 4 || parts[0] != "pbkdf2" {
        return false;
    }
    let iters: u32 = match parts[1].parse() {
        Ok(v) if v >= 1_000 => v,
        _ => return false,
    };
    let salt = parts[2];
    let expected = match hex_decode(parts[3]) {
        Some(v) => v,
        None => return false,
    };
    let actual = pbkdf2_hmac_sha256(password.as_bytes(), salt.as_bytes(), iters);
    constant_time_eq(&actual, &expected)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TokenClaims {
    pub sub: String,
    pub username: String,
    pub is_admin: bool,
    pub exp: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UserRecord {
    pub id: String,
    pub username: String,
    #[serde(default)]
    pub email: String,
    pub password_hash: String,
    pub is_admin: bool,
    pub created_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceRecord {
    pub device_id: String,
    pub secret_hash: String,
    pub owner_user_id: Option<String>,
    pub device_name: String,
    pub alias: Option<String>,
    pub os: String,
    pub last_seen_at: u64,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ServerSettings {
    #[serde(default = "default_true")]
    pub allow_register: bool,
    #[serde(default = "default_true")]
    pub require_email_code: bool,
    #[serde(default)]
    pub smtp: SmtpConfig,
}

impl Default for ServerSettings {
    fn default() -> Self {
        Self {
            allow_register: true,
            require_email_code: true,
            smtp: SmtpConfig::default(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoreFile {
    jwt_secret: String,
    #[serde(default)]
    settings: ServerSettings,
    users: HashMap<String, UserRecord>,
    devices: HashMap<String, DeviceRecord>,
}

pub struct PersistentStore {
    path: PathBuf,
    data: StoreFile,
}

impl PersistentStore {
    pub fn load_or_create(data_dir: &Path, default_allow_register: bool) -> Self {
        let _ = fs::create_dir_all(data_dir);
        let path = data_dir.join("store.json");
        if let Ok(raw) = fs::read_to_string(&path) {
            if let Ok(mut data) = serde_json::from_str::<StoreFile>(&raw) {
                Self::apply_env_smtp_if_empty(&mut data.settings.smtp);
                return Self { path, data };
            }
        }
        let mut settings = ServerSettings {
            allow_register: default_allow_register,
            require_email_code: true,
            smtp: SmtpConfig::default(),
        };
        Self::apply_env_smtp_if_empty(&mut settings.smtp);
        let store = Self {
            path,
            data: StoreFile {
                jwt_secret: random_hex(32),
                settings,
                users: HashMap::new(),
                devices: HashMap::new(),
            },
        };
        store.save();
        store
    }

    fn apply_env_smtp_if_empty(smtp: &mut SmtpConfig) {
        if !smtp.host.trim().is_empty() {
            return;
        }
        if let Ok(host) = std::env::var("SMTP_HOST") {
            if !host.trim().is_empty() {
                smtp.host = host.trim().to_string();
                smtp.port = std::env::var("SMTP_PORT")
                    .ok()
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(465);
                smtp.tls_mode = std::env::var("SMTP_TLS_MODE")
                    .ok()
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| "ssl".to_string());
                smtp.username = std::env::var("SMTP_USER").unwrap_or_default();
                smtp.password = std::env::var("SMTP_PASS").unwrap_or_default();
                smtp.from_email = std::env::var("SMTP_FROM").unwrap_or_default();
                smtp.from_name = std::env::var("SMTP_FROM_NAME")
                    .ok()
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| "RemoteDesk".to_string());
            }
        }
    }

    pub fn settings(&self) -> &ServerSettings {
        &self.data.settings
    }

    pub fn update_settings(&mut self, next: ServerSettings) {
        self.data.settings = next;
        self.save();
    }

    pub fn has_any_user(&self) -> bool {
        !self.data.users.is_empty()
    }

    pub fn is_email_taken(&self, email: &str) -> bool {
        let lower = email.trim().to_lowercase();
        if lower.is_empty() {
            return false;
        }
        self.data
            .users
            .values()
            .any(|u| !u.email.is_empty() && u.email.to_lowercase() == lower)
    }

    fn save(&self) {
        if let Some(parent) = self.path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(json) = serde_json::to_string_pretty(&self.data) {
            let tmp = self.path.with_extension("json.tmp");
            if fs::write(&tmp, &json).is_ok() {
                if fs::rename(&tmp, &self.path).is_err() {
                    let _ = fs::write(&self.path, &json);
                    let _ = fs::remove_file(&tmp);
                }
            }
        }
    }

    pub fn issue_token(&self, user: &UserRecord) -> String {
        let header = URL_SAFE_NO_PAD.encode(r#"{"alg":"HS256","typ":"JWT"}"#);
        let claims = TokenClaims {
            sub: user.id.clone(),
            username: user.username.clone(),
            is_admin: user.is_admin,
            exp: unix_now() + 30 * 24 * 3600, // 30 days
        };
        let payload = URL_SAFE_NO_PAD.encode(serde_json::to_vec(&claims).unwrap_or_default());
        let signing_input = format!("{header}.{payload}");
        let sig = hmac_sha256(self.data.jwt_secret.as_bytes(), signing_input.as_bytes());
        format!("{signing_input}.{}", URL_SAFE_NO_PAD.encode(sig))
    }

    pub fn verify_token(&self, token: &str) -> Option<TokenClaims> {
        let parts: Vec<&str> = token.split('.').collect();
        if parts.len() != 3 {
            return None;
        }
        let signing_input = format!("{}.{}", parts[0], parts[1]);
        let expected_sig = hmac_sha256(self.data.jwt_secret.as_bytes(), signing_input.as_bytes());
        let provided_sig = URL_SAFE_NO_PAD.decode(parts[2]).ok()?;
        if !constant_time_eq(&expected_sig, &provided_sig) {
            return None;
        }
        let payload_bytes = URL_SAFE_NO_PAD.decode(parts[1]).ok()?;
        let claims: TokenClaims = serde_json::from_slice(&payload_bytes).ok()?;
        if claims.exp < unix_now() {
            return None;
        }
        // Ensure user still exists
        let exists = self.data.users.values().any(|u| u.id == claims.sub);
        if !exists {
            return None;
        }
        Some(claims)
    }

    pub fn register_user(
        &mut self,
        username: &str,
        email: &str,
        password: &str,
    ) -> Result<UserRecord, String> {
        let trimmed = username.trim();
        let trimmed_email = email.trim().to_lowercase();
        if trimmed.len() < 3 || trimmed.len() > 32 {
            return Err("用户名长度需在 3-32 个字符之间".into());
        }
        if password.len() < 6 {
            return Err("密码长度至少 6 位".into());
        }
        let key = trimmed.to_lowercase();
        if self.data.users.contains_key(&key) {
            return Err("该用户名已被注册".into());
        }
        if !trimmed_email.is_empty() && self.is_email_taken(&trimmed_email) {
            return Err("该邮箱已被注册".into());
        }
        let is_admin = self.data.users.is_empty();
        let user = UserRecord {
            id: Uuid::new_v4().to_string(),
            username: trimmed.to_string(),
            email: trimmed_email,
            password_hash: hash_password(password),
            is_admin,
            created_at: unix_now(),
        };
        self.data.users.insert(key, user.clone());
        self.save();
        Ok(user)
    }

    pub fn authenticate_user(&self, account: &str, password: &str) -> Result<UserRecord, String> {
        let key = account.trim().to_lowercase();
        let user = self
            .data
            .users
            .get(&key)
            .or_else(|| {
                self.data
                    .users
                    .values()
                    .find(|u| !u.email.is_empty() && u.email.to_lowercase() == key)
            })
            .ok_or_else(|| "账号或密码错误".to_string())?;
        if !verify_password(password, &user.password_hash) {
            return Err("账号或密码错误".into());
        }
        Ok(user.clone())
    }

    pub fn list_all_users(&self) -> Vec<(UserRecord, usize)> {
        let mut out: Vec<(UserRecord, usize)> = self
            .data
            .users
            .values()
            .map(|u| {
                let count = self
                    .data
                    .devices
                    .values()
                    .filter(|d| d.owner_user_id.as_deref() == Some(u.id.as_str()))
                    .count();
                (u.clone(), count)
            })
            .collect();
        out.sort_by(|a, b| b.0.is_admin.cmp(&a.0.is_admin).then(a.0.created_at.cmp(&b.0.created_at)));
        out
    }

    pub fn delete_user(&mut self, user_id: &str) -> Result<(), String> {
        let target_key = self
            .data
            .users
            .iter()
            .find(|(_, u)| u.id == user_id)
            .map(|(k, u)| (k.clone(), u.is_admin));
        let Some((key, is_admin)) = target_key else {
            return Err("用户不存在".into());
        };
        if is_admin {
            let admin_count = self.data.users.values().filter(|u| u.is_admin).count();
            if admin_count <= 1 {
                return Err("不能删除最后一个管理员账号".into());
            }
        }
        self.data.users.remove(&key);
        for dev in self.data.devices.values_mut() {
            if dev.owner_user_id.as_deref() == Some(user_id) {
                dev.owner_user_id = None;
            }
        }
        self.save();
        Ok(())
    }

    pub fn list_all_devices(&self) -> Vec<(DeviceRecord, Option<String>)> {
        let mut out: Vec<(DeviceRecord, Option<String>)> = self
            .data
            .devices
            .values()
            .map(|d| {
                let owner = d
                    .owner_user_id
                    .as_deref()
                    .and_then(|uid| self.username_by_id(uid));
                (d.clone(), owner)
            })
            .collect();
        out.sort_by(|a, b| b.0.last_seen_at.cmp(&a.0.last_seen_at));
        out
    }

    pub fn admin_unbind_device(&mut self, device_id: &str) -> bool {
        let Some(dev) = self.data.devices.get_mut(device_id) else {
            return false;
        };
        dev.owner_user_id = None;
        self.save();
        true
    }

    pub fn admin_delete_device(&mut self, device_id: &str) -> bool {
        let removed = self.data.devices.remove(device_id).is_some();
        if removed {
            self.save();
        }
        removed
    }

    pub fn username_by_id(&self, user_id: &str) -> Option<String> {
        self.data
            .users
            .values()
            .find(|u| u.id == user_id)
            .map(|u| u.username.clone())
    }

    fn allocate_unique_device_id(&self) -> String {
        let mut rng = rand::thread_rng();
        loop {
            let candidate = rng.gen_range(100_000_000u32..999_999_999u32).to_string();
            if !self.data.devices.contains_key(&candidate) {
                return candidate;
            }
        }
    }

    /// Registers/authenticates a host device against its cryptographic `device_secret`.
    /// Returns `(effective_device_id, assigned_new_id, bound_username)`.
    pub fn register_or_verify_device(
        &mut self,
        requested_id: &str,
        device_secret: Option<&str>,
        device_name: &str,
        os: &str,
        owner_user_id: Option<String>,
    ) -> Result<(String, Option<String>, Option<String>), String> {
        let now = unix_now();
        let secret = device_secret.map(str::trim).filter(|s| !s.is_empty());

        let Some(secret_str) = secret else {
            // Legacy client without device_secret: reject if ID is already secret-protected.
            if self.data.devices.contains_key(requested_id) {
                return Err("该设备 ID 已被其他设备加密锁定，请升级客户端".into());
            }
            return Ok((requested_id.to_string(), None, None));
        };

        let secret_hash = sha256_hex(secret_str);

        // 1. Check if requested_id already exists in store.
        if let Some(existing) = self.data.devices.get_mut(requested_id) {
            if constant_time_eq(existing.secret_hash.as_bytes(), secret_hash.as_bytes()) {
                existing.device_name = device_name.to_string();
                existing.os = os.to_string();
                existing.last_seen_at = now;
                if let Some(uid) = owner_user_id {
                    existing.owner_user_id = Some(uid);
                }
                let bound_uid = existing.owner_user_id.clone();
                self.save();
                let bound_name = bound_uid.as_deref().and_then(|id| self.username_by_id(id));
                return Ok((requested_id.to_string(), None, bound_name));
            }
            // Secret mismatch: requested_id belongs to another device!
            // Never overwrite it; check if this secret already has its own device_id, else allocate a new one.
            if let Some(own) = self
                .data
                .devices
                .values_mut()
                .find(|d| constant_time_eq(d.secret_hash.as_bytes(), secret_hash.as_bytes()))
            {
                let own_id = own.device_id.clone();
                own.device_name = device_name.to_string();
                own.os = os.to_string();
                own.last_seen_at = now;
                if let Some(uid) = owner_user_id {
                    own.owner_user_id = Some(uid);
                }
                let bound_uid = own.owner_user_id.clone();
                self.save();
                let bound_name = bound_uid.as_deref().and_then(|id| self.username_by_id(id));
                return Ok((own_id.clone(), Some(own_id), bound_name));
            }

            let new_id = self.allocate_unique_device_id();
            let bound_name = owner_user_id
                .as_deref()
                .and_then(|id| self.username_by_id(id));
            self.data.devices.insert(
                new_id.clone(),
                DeviceRecord {
                    device_id: new_id.clone(),
                    secret_hash,
                    owner_user_id,
                    device_name: device_name.to_string(),
                    alias: None,
                    os: os.to_string(),
                    last_seen_at: now,
                },
            );
            self.save();
            return Ok((new_id.clone(), Some(new_id), bound_name));
        }

        // 2. requested_id is free: also check if this secret was already registered under another ID.
        if let Some(own) = self
            .data
            .devices
            .values_mut()
            .find(|d| constant_time_eq(d.secret_hash.as_bytes(), secret_hash.as_bytes()))
        {
            let own_id = own.device_id.clone();
            own.device_name = device_name.to_string();
            own.os = os.to_string();
            own.last_seen_at = now;
            if let Some(uid) = owner_user_id {
                own.owner_user_id = Some(uid);
            }
            let bound_uid = own.owner_user_id.clone();
            self.save();
            let bound_name = bound_uid.as_deref().and_then(|id| self.username_by_id(id));
            return Ok((own_id.clone(), Some(own_id), bound_name));
        }

        // 3. Brand new device: adopt requested_id and lock it to secret_hash.
        let bound_name = owner_user_id
            .as_deref()
            .and_then(|id| self.username_by_id(id));
        self.data.devices.insert(
            requested_id.to_string(),
            DeviceRecord {
                device_id: requested_id.to_string(),
                secret_hash,
                owner_user_id,
                device_name: device_name.to_string(),
                alias: None,
                os: os.to_string(),
                last_seen_at: now,
            },
        );
        self.save();
        Ok((requested_id.to_string(), None, bound_name))
    }

    pub fn devices_for_user(&self, user_id: &str) -> Vec<DeviceRecord> {
        let mut list: Vec<DeviceRecord> = self
            .data
            .devices
            .values()
            .filter(|d| d.owner_user_id.as_deref() == Some(user_id))
            .cloned()
            .collect();
        list.sort_by(|a, b| b.last_seen_at.cmp(&a.last_seen_at));
        list
    }

    pub fn is_device_owned_by(&self, device_id: &str, user_id: &str) -> bool {
        self.data
            .devices
            .get(device_id)
            .and_then(|d| d.owner_user_id.as_deref())
            == Some(user_id)
    }

    pub fn set_device_alias(
        &mut self,
        device_id: &str,
        user_id: &str,
        alias: Option<String>,
    ) -> bool {
        let Some(dev) = self.data.devices.get_mut(device_id) else {
            return false;
        };
        if dev.owner_user_id.as_deref() != Some(user_id) {
            return false;
        }
        dev.alias = alias.map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
        self.save();
        true
    }

    pub fn unbind_device(&mut self, device_id: &str, user_id: &str) -> bool {
        let Some(dev) = self.data.devices.get_mut(device_id) else {
            return false;
        };
        if dev.owner_user_id.as_deref() != Some(user_id) {
            return false;
        }
        dev.owner_user_id = None;
        dev.alias = None;
        self.save();
        true
    }

    /// Unbinds a device when the device itself signs out (authenticated by device_secret).
    pub fn unbind_self_by_secret(&mut self, device_id: &str, device_secret: &str) -> bool {
        let Some(dev) = self.data.devices.get_mut(device_id) else {
            return false;
        };
        let hash = sha256_hex(device_secret.trim());
        if !constant_time_eq(dev.secret_hash.as_bytes(), hash.as_bytes()) {
            return false;
        }
        dev.owner_user_id = None;
        self.save();
        true
    }
}
