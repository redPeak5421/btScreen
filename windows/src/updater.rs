#![deny(unused_must_use)]

//! Native Windows in-app software updater backed by GitHub Releases & WinHTTP (`winhttp.dll`).
//!
//! Mirrors the macOS `BTScreenUpdate` engine (`SemanticVersion`, `UpdateChannel` routing,
//! `SHA256SUMS` manifest & inline digest verification, and Windows installer selection)
//! with zero external HTTP crate dependencies so corporate proxies and Windows TLS 1.2/1.3
//! root certificates work automatically.

use std::cmp::Ordering;
use std::collections::HashMap;
use std::fmt;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, ensure, Context, Result};
use ring::digest::{Context as DigestContext, SHA256};
use serde::{Deserialize, Serialize};

use crate::crypto::hex_encode;
use crate::settings::UpdateChannel;

/// Canonical GitHub repository slug (`owner/repo`).
pub const GITHUB_REPOSITORY: &str = "redPeak5421/btScreen";

/// Current Windows application version compiled from `windows/Cargo.toml`.
pub const CURRENT_APP_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Single dot-separated prerelease identifier per SemVer 2.0.0 §11.4.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum PrereleaseIdentifier {
    Numeric(u64),
    Alphanumeric(String),
}

impl PrereleaseIdentifier {
    pub fn as_display_string(&self) -> String {
        match self {
            Self::Numeric(n) => n.to_string(),
            Self::Alphanumeric(s) => s.clone(),
        }
    }
}

impl Ord for PrereleaseIdentifier {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self, other) {
            (Self::Numeric(a), Self::Numeric(b)) => a.cmp(b),
            // SemVer 2.0.0 §11.4.1: numeric identifiers always have lower precedence than non-numeric.
            (Self::Numeric(_), Self::Alphanumeric(_)) => Ordering::Less,
            (Self::Alphanumeric(_), Self::Numeric(_)) => Ordering::Greater,
            (Self::Alphanumeric(a), Self::Alphanumeric(b)) => a.cmp(b),
        }
    }
}

impl PartialOrd for PrereleaseIdentifier {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

/// SemVer 2.0 compatible version supporting `v`-prefixed tags, short `major.minor`,
/// build metadata stripping (`+build`), and numeric vs alphanumeric prerelease ordering.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SemanticVersion {
    pub major: u64,
    pub minor: u64,
    pub patch: u64,
    pub extra_core: Vec<u64>,
    pub prerelease: Vec<PrereleaseIdentifier>,
}

impl SemanticVersion {
    pub fn new(major: u64, minor: u64, patch: u64) -> Self {
        Self {
            major,
            minor,
            patch,
            extra_core: Vec::new(),
            prerelease: Vec::new(),
        }
    }

    /// Parses tags such as `"v1.4.0"`, `"V1.4.0-rc.2"`, `"1.4"`, or `"1.4.0+build.42"`.
    pub fn parse(raw: &str) -> Option<Self> {
        let mut cleaned = raw.trim();
        if let Some(rest) = cleaned.strip_prefix('v').or_else(|| cleaned.strip_prefix('V')) {
            cleaned = rest;
        }
        if cleaned.is_empty() {
            return None;
        }

        // Strip optional build metadata (+...)
        if let Some((before_plus, _)) = cleaned.split_once('+') {
            cleaned = before_plus;
        }
        if cleaned.is_empty() {
            return None;
        }

        let (core_part, pre_part) = match cleaned.split_once('-') {
            Some((core, pre)) => {
                if pre.is_empty() {
                    return None;
                }
                (core, Some(pre))
            }
            None => (cleaned, None),
        };

        let mut numbers = Vec::new();
        for seg in core_part.split('.') {
            if seg.is_empty() || !seg.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            numbers.push(seg.parse::<u64>().ok()?);
        }
        if numbers.is_empty() {
            return None;
        }

        let major = numbers[0];
        let minor = *numbers.get(1).unwrap_or(&0);
        let patch = *numbers.get(2).unwrap_or(&0);
        let mut extra_core: Vec<u64> = if numbers.len() > 3 {
            numbers[3..].to_vec()
        } else {
            Vec::new()
        };
        while extra_core.last() == Some(&0) {
            extra_core.pop();
        }

        let mut prerelease = Vec::new();
        if let Some(pre) = pre_part {
            for token in pre.split('.') {
                if token.is_empty() {
                    return None;
                }
                if token.bytes().all(|b| b.is_ascii_digit()) {
                    let n = token.parse::<u64>().ok()?;
                    prerelease.push(PrereleaseIdentifier::Numeric(n));
                } else {
                    prerelease.push(PrereleaseIdentifier::Alphanumeric(token.to_string()));
                }
            }
        }

        Some(Self {
            major,
            minor,
            patch,
            extra_core,
            prerelease,
        })
    }

    pub fn is_prerelease(&self) -> bool {
        !self.prerelease.is_empty()
    }
}

impl fmt::Display for SemanticVersion {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}.{}", self.major, self.minor, self.patch)?;
        for extra in &self.extra_core {
            write!(f, ".{extra}")?;
        }
        if !self.prerelease.is_empty() {
            f.write_str("-")?;
            for (idx, id) in self.prerelease.iter().enumerate() {
                if idx > 0 {
                    f.write_str(".")?;
                }
                f.write_str(&id.as_display_string())?;
            }
        }
        Ok(())
    }
}

impl Ord for SemanticVersion {
    fn cmp(&self, other: &Self) -> Ordering {
        self.major
            .cmp(&other.major)
            .then_with(|| self.minor.cmp(&other.minor))
            .then_with(|| self.patch.cmp(&other.patch))
            .then_with(|| {
                let max_len = self.extra_core.len().max(other.extra_core.len());
                for i in 0..max_len {
                    let a = self.extra_core.get(i).copied().unwrap_or(0);
                    let b = other.extra_core.get(i).copied().unwrap_or(0);
                    let ord = a.cmp(&b);
                    if ord != Ordering::Equal {
                        return ord;
                    }
                }
                Ordering::Equal
            })
            .then_with(|| match (self.prerelease.is_empty(), other.prerelease.is_empty()) {
                (true, true) => Ordering::Equal,
                // Stable release has higher precedence than a pre-release of the same core version.
                (true, false) => Ordering::Greater,
                (false, true) => Ordering::Less,
                (false, false) => self.prerelease.cmp(&other.prerelease),
            })
    }
}

impl PartialOrd for SemanticVersion {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

/// Asset attached to a GitHub Release (`assets[]`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitHubReleaseAsset {
    #[serde(default)]
    pub id: u64,
    pub name: String,
    #[serde(default)]
    pub content_type: String,
    #[serde(default)]
    pub size: u64,
    pub browser_download_url: String,
    #[serde(default)]
    pub digest: Option<String>,
}

impl GitHubReleaseAsset {
    /// Extracts a lowercase 64-hex SHA-256 string when GitHub returns `digest: "sha256:<hex>"`.
    pub fn inline_sha256_hex(&self) -> Option<String> {
        let raw = self.digest.as_deref()?.trim().to_ascii_lowercase();
        let hex = raw.strip_prefix("sha256:")?;
        if is_valid_sha256_hex(hex) {
            Some(hex.to_string())
        } else {
            None
        }
    }

    /// Returns `true` if this asset is a SHA-256 checksum manifest file.
    pub fn is_checksum_manifest(&self) -> bool {
        let lower = self.name.to_ascii_lowercase();
        lower == "sha256sums.txt"
            || lower == "sha256sums"
            || lower == "sha256sums-windows.txt"
            || lower.ends_with(".sha256")
            || lower.ends_with(".sha256.txt")
            || ((lower.contains("checksum") || lower.contains("sha256sums"))
                && lower.ends_with(".txt"))
    }
}

/// Single GitHub Release entry returned by `/repos/{owner}/{repo}/releases`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitHubRelease {
    pub tag_name: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub body: Option<String>,
    pub html_url: String,
    #[serde(default)]
    pub draft: bool,
    #[serde(default)]
    pub prerelease: bool,
    #[serde(default)]
    pub published_at: Option<String>,
    #[serde(default)]
    pub assets: Vec<GitHubReleaseAsset>,
}

impl GitHubRelease {
    pub fn parsed_version(&self) -> Option<SemanticVersion> {
        SemanticVersion::parse(&self.tag_name)
            .or_else(|| self.name.as_deref().and_then(SemanticVersion::parse))
    }

    /// Picks the best SHA-256 checksum manifest asset (preferring Windows-specific or `SHA256SUMS.txt`).
    pub fn checksum_asset(&self) -> Option<&GitHubReleaseAsset> {
        self.assets
            .iter()
            .filter(|a| a.is_checksum_manifest())
            .max_by_key(|a| {
                let lower = a.name.to_ascii_lowercase();
                if lower == "sha256sums-windows.txt" {
                    30
                } else if lower == "sha256sums.txt" {
                    20
                } else if lower.contains("windows") {
                    15
                } else {
                    10
                }
            })
    }
}

/// UI-ready update candidate discovered on GitHub Releases.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReleaseUpdateCandidate {
    pub version: SemanticVersion,
    pub tag_name: String,
    pub title: String,
    pub release_notes: String,
    pub html_url: String,
    pub published_at: Option<String>,
    pub is_prerelease: bool,
    pub primary_asset: Option<GitHubReleaseAsset>,
    pub checksum_asset: Option<GitHubReleaseAsset>,
}

impl ReleaseUpdateCandidate {
    /// Formats the downloadable installer asset size (e.g. `"6.4 MB"` or `"512 KB"`).
    pub fn formatted_asset_size(&self) -> String {
        let Some(bytes) = self.primary_asset.as_ref().map(|a| a.size) else {
            return String::new();
        };
        if bytes == 0 {
            return String::new();
        }
        let mb = bytes as f64 / (1024.0 * 1024.0);
        if mb >= 1.0 {
            format!("{mb:.1} MB")
        } else {
            let kb = (bytes as f64 / 1024.0).max(1.0);
            format!("{kb:.0} KB")
        }
    }

    /// Returns a concise single-line summary of the release notes suitable for compact UI cards.
    pub fn brief_notes(&self) -> String {
        let trimmed = self.release_notes.trim();
        if trimmed.is_empty() {
            return "包含稳定性改进与体验优化。".to_string();
        }
        let first_line = trimmed
            .lines()
            .map(|l| l.trim().trim_start_matches(['#', '-', '*', ' ']))
            .find(|l| !l.is_empty())
            .unwrap_or("包含稳定性改进与体验优化。");
        let chars: Vec<char> = first_line.chars().collect();
        if chars.len() > 80 {
            format!("{}…", chars[..78].iter().collect::<String>())
        } else {
            first_line.to_string()
        }
    }
}

/// Outcome of evaluating GitHub Releases against the running version and selected channel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UpdateCheckOutcome {
    UpToDate {
        current: SemanticVersion,
        note: Option<String>,
    },
    UpdateAvailable(ReleaseUpdateCandidate),
}

fn is_valid_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn basename(path: &str) -> &str {
    path.rsplit(['/', '\\']).next().unwrap_or(path).trim()
}

/// Parses GNU (`<hex>  <file>` / `<hex> *<file>`) and BSD (`SHA256 (<file>) = <hex>`)
/// SHA-256 checksum manifests into a `{filename -> lowercase_64_hex}` map.
pub fn parse_sha256_manifest(text: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for raw_line in text.replace("\r\n", "\n").lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }

        // BSD format: SHA256 (btScreen-Setup-1.4.0-windows-x64.exe) = <64-hex>
        if line.len() >= 6 && line[..6].eq_ignore_ascii_case("SHA256") {
            if let (Some(open), Some(close)) = (line.find('('), line.rfind(')')) {
                if open < close {
                    if let Some(eq_rel) = line[close..].find('=') {
                        let file = basename(&line[open + 1..close]);
                        let hash = line[close + eq_rel + 1..].trim().to_ascii_lowercase();
                        if !file.is_empty() && is_valid_sha256_hex(&hash) {
                            map.insert(file.to_string(), hash);
                        }
                        continue;
                    }
                }
            }
        }

        // GNU format: <64-hex>  <file> or <64-hex> *<file>
        let mut parts = line.splitn(2, |c: char| c == ' ' || c == '\t');
        let Some(raw_hash) = parts.next() else {
            continue;
        };
        let Some(raw_file) = parts.next() else {
            continue;
        };
        let hash = raw_hash.trim().to_ascii_lowercase();
        let file_trimmed = raw_file.trim().trim_start_matches('*').trim();
        let file = basename(file_trimmed);
        if is_valid_sha256_hex(&hash) && !file.is_empty() {
            map.insert(file.to_string(), hash);
        }
    }
    map
}

/// Selects the best Windows installer `.exe` asset from a GitHub Release,
/// prioritizing `btScreen-Setup-*-windows-x64.exe`, then non-portable `windows*.exe`,
/// and strictly rejecting macOS/Linux/archive/portable/dSYM artifacts.
pub fn preferred_windows_installer_asset(
    assets: &[GitHubReleaseAsset],
) -> Option<GitHubReleaseAsset> {
    let target_is_arm64 = std::env::consts::ARCH == "aarch64";

    assets
        .iter()
        .filter_map(|asset| {
            let lower = asset.name.to_ascii_lowercase();
            if !lower.ends_with(".exe") {
                return None;
            }
            if asset.is_checksum_manifest()
                || lower.contains("portable")
                || lower.contains("macos")
                || lower.contains("darwin")
                || lower.contains("linux")
                || lower.contains(".dmg")
                || lower.contains(".pkg")
                || lower.contains(".zip")
                || lower.contains("dsym")
            {
                return None;
            }

            let mut score: i32 = 10;
            if lower.starts_with("btscreen-setup-") && lower.contains("windows") {
                score += 300;
            } else if lower.contains("setup") && lower.contains("windows") {
                score += 220;
            } else if lower.contains("windows") || lower.contains("win64") || lower.contains("win32") {
                score += 140;
            } else if lower.contains("setup") || lower.contains("installer") {
                score += 80;
            }

            if lower.contains("btscreen") {
                score += 40;
            }

            if target_is_arm64 {
                if lower.contains("arm64") || lower.contains("aarch64") {
                    score += 50;
                } else if lower.contains("x64") || lower.contains("x86_64") {
                    score += 10;
                }
            } else if lower.contains("x64") || lower.contains("x86_64") || lower.contains("amd64") {
                score += 50;
            } else if lower.contains("arm64") || lower.contains("aarch64") {
                // Reject arm64-only installer on x64 Windows
                return None;
            }

            Some((score, asset))
        })
        .max_by_key(|(score, _)| *score)
        .map(|(_, asset)| asset.clone())
}

/// Validates a GitHub repository slug (`owner/repo`).
pub fn is_valid_repository_slug(slug: &str) -> bool {
    let mut parts = slug.trim().split('/');
    let Some(owner) = parts.next() else {
        return false;
    };
    let Some(repo) = parts.next() else {
        return false;
    };
    if parts.next().is_some() || owner.is_empty() || repo.is_empty() {
        return false;
    }
    let valid_part = |p: &str| {
        p.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_'))
    };
    valid_part(owner) && valid_part(repo)
}

/// Evaluates fetched GitHub Releases against `current_version` and `channel`.
pub fn evaluate_releases(
    releases: &[GitHubRelease],
    current_version: &str,
    channel: UpdateChannel,
) -> Result<UpdateCheckOutcome> {
    let current = SemanticVersion::parse(current_version)
        .ok_or_else(|| anyhow!("当前应用版本号无法解析：{current_version}"))?;
    let include_prereleases = channel.includes_prereleases();

    let best_eligible = releases
        .iter()
        .filter(|rel| !rel.draft && (include_prereleases || !rel.prerelease))
        .filter_map(|rel| {
            let ver = rel.parsed_version()?;
            if !include_prereleases && ver.is_prerelease() {
                return None;
            }
            Some((rel, ver))
        })
        .max_by(|a, b| a.1.cmp(&b.1));

    let has_newer_prerelease = !include_prereleases
        && releases.iter().any(|rel| {
            if rel.draft {
                return false;
            }
            let Some(ver) = rel.parsed_version() else {
                return false;
            };
            (rel.prerelease || ver.is_prerelease()) && ver > current
        });

    let Some((best_rel, best_ver)) = best_eligible else {
        let note = if has_newer_prerelease {
            Some("暂无更新的正式版，可切换「预览版 Pre」检查".to_string())
        } else if include_prereleases {
            Some("仓库暂无已发布的版本".to_string())
        } else {
            Some("仓库暂无已发布的正式版本".to_string())
        };
        return Ok(UpdateCheckOutcome::UpToDate { current, note });
    };

    if best_ver <= current {
        let note = if has_newer_prerelease {
            Some("暂无更新的正式版，可切换「预览版 Pre」检查".to_string())
        } else if !include_prereleases && best_ver < current {
            Some(format!("最新正式版为 v{best_ver}"))
        } else {
            None
        };
        return Ok(UpdateCheckOutcome::UpToDate { current, note });
    }

    let title = best_rel
        .name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| format!("btScreen {}", best_rel.tag_name));
    let notes = best_rel
        .body
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| "包含稳定性改进与体验优化。".to_string());

    let candidate = ReleaseUpdateCandidate {
        version: best_ver.clone(),
        tag_name: best_rel.tag_name.clone(),
        title,
        release_notes: notes,
        html_url: best_rel.html_url.clone(),
        published_at: best_rel.published_at.clone(),
        is_prerelease: best_rel.prerelease || best_ver.is_prerelease(),
        primary_asset: preferred_windows_installer_asset(&best_rel.assets),
        checksum_asset: best_rel.checksum_asset().cloned(),
    };

    Ok(UpdateCheckOutcome::UpdateAvailable(candidate))
}

/// Streams a local file and verifies its lowercase SHA-256 hex digest against `expected_hex`.
pub fn verify_file_sha256(path: &Path, expected_hex: &str) -> Result<String> {
    let expected = expected_hex.trim().to_ascii_lowercase();
    ensure!(
        is_valid_sha256_hex(&expected),
        "无效的期望 SHA-256 校验值"
    );

    let mut file = fs::File::open(path)
        .with_context(|| format!("无法打开下载文件进行 SHA-256 校验: {}", path.display()))?;
    let mut ctx = DigestContext::new(&SHA256);
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        ctx.update(&buf[..n]);
    }
    let actual = hex_encode(ctx.finish().as_ref());
    if actual != expected {
        bail!(
            "安装包 SHA-256 校验未通过（期望 {}…，实际 {}…），已安全中止升级",
            &expected[..12],
            &actual[..12]
        );
    }
    Ok(actual)
}

/// Fetches recent GitHub Releases for `repo` (e.g. `"redPeak5421/btScreen"`) over native Windows WinHTTP.
pub fn fetch_github_releases(repo: &str) -> Result<Vec<GitHubRelease>> {
    let trimmed = repo.trim();
    ensure!(
        is_valid_repository_slug(trimmed),
        "GitHub 仓库配置格式无效：{trimmed}（应为 owner/repo）"
    );
    let url = format!("https://api.github.com/repos/{trimmed}/releases?per_page=15");
    let body = http_get_bytes(&url, true)?;
    let releases: Vec<GitHubRelease> = serde_json::from_slice(&body)
        .context("解析 GitHub Releases JSON 响应失败")?;
    Ok(releases)
}

/// End-to-end update check against GitHub Releases for `repo`, `current_version`, and `channel`.
pub fn check_for_updates(
    repo: &str,
    current_version: &str,
    channel: UpdateChannel,
) -> Result<UpdateCheckOutcome> {
    let releases = fetch_github_releases(repo)?;
    evaluate_releases(&releases, current_version, channel)
}

/// Downloads the Windows installer from `candidate` to `%TEMP%\btScreen-Update\`, verifies
/// its SHA-256 digest against GitHub's inline `digest` or `SHA256SUMS*.txt` manifest when
/// present, and returns the verified local file path.
pub fn download_and_verify_installer(candidate: &ReleaseUpdateCandidate) -> Result<PathBuf> {
    let asset = candidate
        .primary_asset
        .as_ref()
        .ok_or_else(|| anyhow!("该版本尚未包含 Windows 安装包附件，请前往 GitHub Release 页面下载"))?;

    let safe_name = basename(&asset.name);
    ensure!(
        !safe_name.is_empty() && !safe_name.contains(".."),
        "安装包文件名异常: {}",
        asset.name
    );

    let update_dir = std::env::temp_dir().join("btScreen-Update");
    fs::create_dir_all(&update_dir)
        .with_context(|| format!("创建更新临时目录失败: {}", update_dir.display()))?;
    let dest_path = update_dir.join(safe_name);

    http_download_to_file(&asset.browser_download_url, &dest_path)?;

    let expected_sha = if let Some(inline) = asset.inline_sha256_hex() {
        Some(inline)
    } else if let Some(ref cs_asset) = candidate.checksum_asset {
        match http_get_bytes(&cs_asset.browser_download_url, false) {
            Ok(bytes) => {
                let text = String::from_utf8_lossy(&bytes);
                let manifest = parse_sha256_manifest(&text);
                manifest.get(safe_name).cloned().or_else(|| {
                    manifest
                        .iter()
                        .find(|(k, _)| k.eq_ignore_ascii_case(safe_name))
                        .map(|(_, v)| v.clone())
                })
            }
            Err(err) => {
                let _ = fs::remove_file(&dest_path);
                return Err(err.context("下载 SHA256SUMS 校验文件失败，已中止安装"));
            }
        }
    } else {
        None
    };

    if let Some(expected) = expected_sha {
        if let Err(err) = verify_file_sha256(&dest_path, &expected) {
            let _ = fs::remove_file(&dest_path);
            return Err(err);
        }
    }

    Ok(dest_path)
}

/// Launches a downloaded Windows `.exe` installer or opens an `https://` release URL via `ShellExecuteW`.
pub fn launch_installer_or_url(path_or_url: &str) -> Result<()> {
    let target = path_or_url.trim();
    ensure!(!target.is_empty(), "启动目标路径或链接为空");

    #[cfg(windows)]
    {
        use std::ptr;
        use windows_sys::Win32::UI::Shell::ShellExecuteW;
        use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

        let op_w: Vec<u16> = "open\0".encode_utf16().collect();
        let target_w: Vec<u16> = target.encode_utf16().chain(std::iter::once(0)).collect();
        let ret = unsafe {
            ShellExecuteW(
                ptr::null_mut(),
                op_w.as_ptr(),
                target_w.as_ptr(),
                ptr::null(),
                ptr::null(),
                SW_SHOWNORMAL,
            )
        } as isize;
        if ret <= 32 {
            bail!("启动安装程序或打开网页失败 (ShellExecuteW 返回 {ret})");
        }
        Ok(())
    }

    #[cfg(not(windows))]
    {
        let _ = target;
        Ok(())
    }
}

fn http_get_bytes(url: &str, github_api_headers: bool) -> Result<Vec<u8>> {
    #[cfg(windows)]
    {
        winhttp_impl::get_bytes(url, github_api_headers)
    }
    #[cfg(not(windows))]
    {
        let _ = (url, github_api_headers);
        bail!("WinHTTP is only available on Windows")
    }
}

fn http_download_to_file(url: &str, dest_path: &Path) -> Result<()> {
    #[cfg(windows)]
    {
        winhttp_impl::download_to_file(url, dest_path)
    }
    #[cfg(not(windows))]
    {
        let _ = (url, dest_path);
        bail!("WinHTTP is only available on Windows")
    }
}

#[cfg(windows)]
mod winhttp_impl {
    use super::*;
    use std::ffi::c_void;
    use std::io::Write;
    use std::mem::{size_of, zeroed};
    use std::ptr;

    use windows_sys::Win32::Foundation::GetLastError;
    use windows_sys::Win32::Networking::WinHttp::{
        WinHttpAddRequestHeaders, WinHttpCloseHandle, WinHttpConnect, WinHttpCrackUrl,
        WinHttpOpen, WinHttpOpenRequest, WinHttpQueryDataAvailable, WinHttpQueryHeaders,
        WinHttpReadData, WinHttpReceiveResponse, WinHttpSendRequest, WinHttpSetTimeouts,
        URL_COMPONENTS, WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
        WINHTTP_ADDREQ_FLAG_ADD, WINHTTP_ADDREQ_FLAG_REPLACE, WINHTTP_FLAG_SECURE,
        WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_QUERY_STATUS_CODE,
    };

    const INTERNET_SCHEME_HTTPS: i32 = 2;

    struct WinHttpHandle(*mut c_void);

    impl WinHttpHandle {
        fn new(raw: *mut c_void) -> Option<Self> {
            if raw.is_null() {
                None
            } else {
                Some(Self(raw))
            }
        }

        fn as_ptr(&self) -> *mut c_void {
            self.0
        }
    }

    impl Drop for WinHttpHandle {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe {
                    let _ = WinHttpCloseHandle(self.0);
                }
                self.0 = ptr::null_mut();
            }
        }
    }

    fn to_wide_null(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    struct CrackedUrl {
        host: Vec<u16>,
        port: u16,
        path_and_query: Vec<u16>,
        is_https: bool,
    }

    fn crack_url(url: &str) -> Result<CrackedUrl> {
        let url_w = to_wide_null(url);
        let mut host_buf = vec![0u16; 512];
        let mut path_buf = vec![0u16; 4096];
        let mut extra_buf = vec![0u16; 4096];

        let mut comps: URL_COMPONENTS = unsafe { zeroed() };
        comps.dwStructSize = size_of::<URL_COMPONENTS>() as u32;
        comps.lpszHostName = host_buf.as_mut_ptr();
        comps.dwHostNameLength = host_buf.len() as u32;
        comps.lpszUrlPath = path_buf.as_mut_ptr();
        comps.dwUrlPathLength = path_buf.len() as u32;
        comps.lpszExtraInfo = extra_buf.as_mut_ptr();
        comps.dwExtraInfoLength = extra_buf.len() as u32;

        let ok = unsafe { WinHttpCrackUrl(url_w.as_ptr(), (url_w.len() - 1) as u32, 0, &mut comps) };
        if ok == 0 {
            let err = unsafe { GetLastError() };
            bail!("解析更新 URL 失败 (WinHTTP error {err})");
        }

        let host_len = comps.dwHostNameLength as usize;
        let path_len = comps.dwUrlPathLength as usize;
        let extra_len = comps.dwExtraInfoLength as usize;

        let mut host = host_buf[..host_len].to_vec();
        host.push(0);

        let mut path_and_query = Vec::with_capacity(path_len + extra_len + 2);
        if path_len == 0 {
            path_and_query.push('/' as u16);
        } else {
            path_and_query.extend_from_slice(&path_buf[..path_len]);
        }
        if extra_len > 0 {
            path_and_query.extend_from_slice(&extra_buf[..extra_len]);
        }
        path_and_query.push(0);

        Ok(CrackedUrl {
            host,
            port: comps.nPort,
            path_and_query,
            is_https: comps.nScheme == INTERNET_SCHEME_HTTPS,
        })
    }

    fn execute_get_request<W: Write>(
        url: &str,
        github_api_headers: bool,
        receive_timeout_ms: i32,
        writer: &mut W,
    ) -> Result<()> {
        let cracked = crack_url(url)?;
        let ua = to_wide_null(&format!("btScreen/{CURRENT_APP_VERSION} (Windows)"));

        let session = unsafe {
            let h = WinHttpOpen(
                ua.as_ptr(),
                WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                ptr::null(),
                ptr::null(),
                0,
            );
            if !h.is_null() {
                WinHttpHandle::new(h)
            } else {
                WinHttpHandle::new(WinHttpOpen(
                    ua.as_ptr(),
                    WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
                    ptr::null(),
                    ptr::null(),
                    0,
                ))
            }
        }
        .ok_or_else(|| anyhow!("初始化 WinHTTP 会话失败 (error {})", unsafe { GetLastError() }))?;

        unsafe {
            let _ = WinHttpSetTimeouts(
                session.as_ptr(),
                10_000,
                15_000,
                15_000,
                receive_timeout_ms,
            );
        }

        let connect = WinHttpHandle::new(unsafe {
            WinHttpConnect(session.as_ptr(), cracked.host.as_ptr(), cracked.port, 0)
        })
        .ok_or_else(|| anyhow!("连接更新服务器失败 (error {})", unsafe { GetLastError() }))?;

        let verb_get = to_wide_null("GET");
        let flags = if cracked.is_https {
            WINHTTP_FLAG_SECURE
        } else {
            0
        };
        let request = WinHttpHandle::new(unsafe {
            WinHttpOpenRequest(
                connect.as_ptr(),
                verb_get.as_ptr(),
                cracked.path_and_query.as_ptr(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                flags,
            )
        })
        .ok_or_else(|| anyhow!("创建 HTTP 请求失败 (error {})", unsafe { GetLastError() }))?;

        if github_api_headers {
            let headers = to_wide_null(
                "Accept: application/vnd.github+json\r\nX-GitHub-Api-Version: 2022-11-28\r\n",
            );
            unsafe {
                let _ = WinHttpAddRequestHeaders(
                    request.as_ptr(),
                    headers.as_ptr(),
                    u32::MAX,
                    WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_REPLACE,
                );
            }
        }

        let sent = unsafe {
            WinHttpSendRequest(
                request.as_ptr(),
                ptr::null(),
                0,
                ptr::null(),
                0,
                0,
                0,
            )
        };
        if sent == 0 {
            let err = unsafe { GetLastError() };
            bail!("发送 HTTPS 请求失败，请检查网络或代理设置 (WinHTTP error {err})");
        }

        let received = unsafe { WinHttpReceiveResponse(request.as_ptr(), ptr::null_mut()) };
        if received == 0 {
            let err = unsafe { GetLastError() };
            bail!("接收更新服务器响应超时或失败 (WinHTTP error {err})");
        }

        let mut status_code: u32 = 0;
        let mut status_size: u32 = size_of::<u32>() as u32;
        let queried = unsafe {
            WinHttpQueryHeaders(
                request.as_ptr(),
                WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                ptr::null(),
                &mut status_code as *mut u32 as *mut c_void,
                &mut status_size,
                ptr::null_mut(),
            )
        };
        if queried == 0 {
            let err = unsafe { GetLastError() };
            bail!("读取 HTTP 状态码失败 (WinHTTP error {err})");
        }

        if status_code == 403 {
            bail!("GitHub API 访问受限（HTTP 403，可能触发匿名请求频率限制，请稍后重试）");
        }
        if !(200..=299).contains(&status_code) {
            bail!("请求 GitHub 更新失败（HTTP {status_code}）");
        }

        let mut chunk = vec![0u8; 64 * 1024];
        loop {
            let mut available: u32 = 0;
            let ok_avail = unsafe { WinHttpQueryDataAvailable(request.as_ptr(), &mut available) };
            if ok_avail == 0 {
                let err = unsafe { GetLastError() };
                bail!("读取响应数据长度失败 (WinHTTP error {err})");
            }
            if available == 0 {
                break;
            }
            let to_read = (available as usize).min(chunk.len()) as u32;
            let mut read_bytes: u32 = 0;
            let ok_read = unsafe {
                WinHttpReadData(
                    request.as_ptr(),
                    chunk.as_mut_ptr() as *mut c_void,
                    to_read,
                    &mut read_bytes,
                )
            };
            if ok_read == 0 {
                let err = unsafe { GetLastError() };
                bail!("下载数据流中断 (WinHTTP error {err})");
            }
            if read_bytes == 0 {
                break;
            }
            writer
                .write_all(&chunk[..read_bytes as usize])
                .context("写入下载缓冲区失败")?;
        }
        writer.flush().context("刷新下载数据失败")?;
        Ok(())
    }

    pub(super) fn get_bytes(url: &str, github_api_headers: bool) -> Result<Vec<u8>> {
        let mut out = Vec::new();
        execute_get_request(url, github_api_headers, 25_000, &mut out)?;
        Ok(out)
    }

    pub(super) fn download_to_file(url: &str, dest_path: &Path) -> Result<()> {
        let tmp_path = dest_path.with_extension("part");
        let result = (|| -> Result<()> {
            let mut file = fs::File::create(&tmp_path)
                .with_context(|| format!("创建临时安装包文件失败: {}", tmp_path.display()))?;
            execute_get_request(url, false, 180_000, &mut file)?;
            Ok(())
        })();

        if let Err(err) = result {
            let _ = fs::remove_file(&tmp_path);
            return Err(err);
        }

        if let Err(err) = fs::rename(&tmp_path, dest_path) {
            let _ = fs::remove_file(&tmp_path);
            return Err(err).context("保存已下载安装包失败");
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto::sha256_hex;
    use uuid::Uuid;

    fn make_asset(name: &str, size: u64) -> GitHubReleaseAsset {
        GitHubReleaseAsset {
            id: 1,
            name: name.to_string(),
            content_type: "application/octet-stream".to_string(),
            size,
            browser_download_url: format!("https://example.com/{name}"),
            digest: None,
        }
    }

    fn make_release(
        tag: &str,
        prerelease: bool,
        draft: bool,
        assets: Vec<GitHubReleaseAsset>,
    ) -> GitHubRelease {
        GitHubRelease {
            tag_name: tag.to_string(),
            name: Some(format!("btScreen {tag}")),
            body: Some("- 改进体验\n- 修复问题".to_string()),
            html_url: format!("https://github.com/redPeak5421/btScreen/releases/tag/{tag}"),
            draft,
            prerelease,
            published_at: Some("2026-12-04T02:00:00Z".to_string()),
            assets,
        }
    }

    #[test]
    fn semver_parsing_and_precedence_matches_macos_tests() {
        let v120 = SemanticVersion::parse("v1.2.0").unwrap();
        let v130 = SemanticVersion::parse("V1.3.0").unwrap();
        let v130_short = SemanticVersion::parse("1.3").unwrap();
        let v130_build = SemanticVersion::parse("v1.3.0+build.42").unwrap();
        let v1100 = SemanticVersion::parse("v1.10.0").unwrap();
        let v130_alpha1 = SemanticVersion::parse("v1.3.0-alpha.1").unwrap();
        let v130_beta1 = SemanticVersion::parse("v1.3.0-beta.1").unwrap();
        let v130_beta2 = SemanticVersion::parse("v1.3.0-beta.2").unwrap();
        let v130_beta10 = SemanticVersion::parse("v1.3.0-beta.10").unwrap();
        let v130_num = SemanticVersion::parse("v1.3.0-1").unwrap();
        let v130_str = SemanticVersion::parse("v1.3.0-alpha").unwrap();

        assert_eq!(v130, v130_short);
        assert_eq!(v130, v130_build);
        assert!(v120 < v130);
        assert!(v130 < v1100);
        assert!(v130_num < v130_str); // SemVer 2.0 numeric < alphanumeric
        assert!(v130_alpha1 < v130_beta1);
        assert!(v130_beta1 < v130_beta2);
        assert!(v130_beta2 < v130_beta10);
        assert!(v130_beta10 < v130);
        assert!(v130_alpha1.is_prerelease());
        assert!(!v130.is_prerelease());
        assert_eq!(v130_beta10.to_string(), "1.3.0-beta.10");

        assert!(SemanticVersion::parse("").is_none());
        assert!(SemanticVersion::parse("v").is_none());
        assert!(SemanticVersion::parse("latest").is_none());
        assert!(SemanticVersion::parse("1.2.x").is_none());
        assert!(SemanticVersion::parse("1.2.0-").is_none());
        assert!(SemanticVersion::parse("1.2.0-rc..1").is_none());
    }

    #[test]
    fn parse_sha256_manifest_supports_gnu_binary_and_bsd_formats() {
        let h1 = "a1".repeat(32);
        let h2 = "b2".repeat(32);
        let h3 = "c3".repeat(32);

        let text = format!(
            "# Checksums\n\
             {h1}  btScreen-Setup-1.4.0-windows-x64.exe\n\
             {h2} *dist/btScreen-1.4.0-macOS-Universal.zip\n\
             SHA256 (btScreen-1.4.0-macOS-Universal.dmg) = {}\n\
             invalid line\n",
            h3.to_ascii_uppercase()
        );

        let parsed = parse_sha256_manifest(&text);
        assert_eq!(
            parsed.get("btScreen-Setup-1.4.0-windows-x64.exe"),
            Some(&h1)
        );
        assert_eq!(
            parsed.get("btScreen-1.4.0-macOS-Universal.zip"),
            Some(&h2)
        );
        assert_eq!(
            parsed.get("btScreen-1.4.0-macOS-Universal.dmg"),
            Some(&h3)
        );

        let mut asset = make_asset("btScreen-Setup-1.4.0-windows-x64.exe", 1024);
        asset.digest = Some(format!("sha256:{}", h1.to_ascii_uppercase()));
        assert_eq!(asset.inline_sha256_hex(), Some(h1));
    }

    #[test]
    fn preferred_windows_installer_selects_setup_exe_and_rejects_foreign_assets() {
        let assets = vec![
            make_asset("SHA256SUMS.txt", 256),
            make_asset("btScreen-1.4.0-macOS-Universal.zip", 5_000_000),
            make_asset("btScreen-1.4.0-macOS-Universal.dmg", 5_100_000),
            make_asset("btScreen-1.4.0-macOS-Universal.pkg", 5_200_000),
            make_asset("btScreen-1.4.0-windows-x64-portable.exe", 6_000_000),
            make_asset("btScreen-Setup-1.4.0-windows-x64.exe", 6_669_179),
        ];

        let selected = preferred_windows_installer_asset(&assets).expect("windows setup exe");
        assert_eq!(selected.name, "btScreen-Setup-1.4.0-windows-x64.exe");

        // Fallback to any non-portable windows*.exe
        let fallback_assets = vec![
            make_asset("btScreen-1.4.0-macOS-Universal.dmg", 5_000_000),
            make_asset("btScreen-windows-x64.exe", 4_000_000),
        ];
        assert_eq!(
            preferred_windows_installer_asset(&fallback_assets)
                .unwrap()
                .name,
            "btScreen-windows-x64.exe"
        );

        // macOS-only release yields None
        let mac_only = vec![
            make_asset("btScreen-1.4.0-macOS-Universal.zip", 5_000_000),
            make_asset("btScreen-1.4.0-macOS-Universal.dmg", 5_100_000),
        ];
        assert!(preferred_windows_installer_asset(&mac_only).is_none());
    }

    #[test]
    fn evaluate_releases_handles_release_vs_prerelease_channels_and_graduation() {
        let stable_134 = make_release(
            "v1.3.4",
            false,
            false,
            vec![make_asset("btScreen-Setup-1.3.4-windows-x64.exe", 6_000_000)],
        );
        let rc_140 = make_release(
            "v1.4.0-rc.1",
            true,
            false,
            vec![
                make_asset("btScreen-Setup-1.4.0-rc.1-windows-x64.exe", 6_669_179),
                make_asset("SHA256SUMS-windows.txt", 128),
            ],
        );
        let draft_200 = make_release("v2.0.0", false, true, vec![]);

        let list = vec![draft_200, rc_140.clone(), stable_134.clone()];

        // 1. On Release channel at 1.3.4 with newer RC available -> UpToDate with switch-to-Pre hint!
        let rel_134 = evaluate_releases(&list, "1.3.4", UpdateChannel::Release).unwrap();
        assert_eq!(
            rel_134,
            UpdateCheckOutcome::UpToDate {
                current: SemanticVersion::new(1, 3, 4),
                note: Some("暂无更新的正式版，可切换「预览版 Pre」检查".to_string()),
            }
        );

        // 2. On Prerelease channel at 1.3.4 -> finds v1.4.0-rc.1
        let pre_134 = evaluate_releases(&list, "1.3.4", UpdateChannel::Prerelease).unwrap();
        match pre_134 {
            UpdateCheckOutcome::UpdateAvailable(cand) => {
                assert_eq!(cand.tag_name, "v1.4.0-rc.1");
                assert!(cand.is_prerelease);
                assert_eq!(
                    cand.primary_asset.as_ref().unwrap().name,
                    "btScreen-Setup-1.4.0-rc.1-windows-x64.exe"
                );
                assert_eq!(
                    cand.checksum_asset.as_ref().unwrap().name,
                    "SHA256SUMS-windows.txt"
                );
                assert_eq!(cand.formatted_asset_size(), "6.4 MB");
            }
            other => panic!("expected UpdateAvailable, got {other:?}"),
        }

        // 3. On Prerelease channel at 1.4.0-rc.1 when stable 1.4.0 arrives -> graduates smoothly
        let stable_140 = make_release(
            "v1.4.0",
            false,
            false,
            vec![make_asset("btScreen-Setup-1.4.0-windows-x64.exe", 6_800_000)],
        );
        let graduated =
            evaluate_releases(&[stable_140, rc_140], "1.4.0-rc.1", UpdateChannel::Prerelease)
                .unwrap();
        match graduated {
            UpdateCheckOutcome::UpdateAvailable(cand) => {
                assert_eq!(cand.version, SemanticVersion::new(1, 4, 0));
                assert!(!cand.is_prerelease);
            }
            other => panic!("expected graduation to 1.4.0, got {other:?}"),
        }

        // 4. Prerelease-only repo on Release channel -> UpToDate with Pre hint
        let pre_only = vec![make_release("v0.9.0-rc.1", true, false, vec![])];
        let pre_only_outcome =
            evaluate_releases(&pre_only, "0.8.0", UpdateChannel::Release).unwrap();
        assert_eq!(
            pre_only_outcome,
            UpdateCheckOutcome::UpToDate {
                current: SemanticVersion::new(0, 8, 0),
                note: Some("暂无更新的正式版，可切换「预览版 Pre」检查".to_string()),
            }
        );

        // 5. Release channel with NO newer prerelease & already latest -> UpToDate(note: None)
        let latest_only = vec![stable_134];
        assert_eq!(
            evaluate_releases(&latest_only, "1.3.4", UpdateChannel::Release).unwrap(),
            UpdateCheckOutcome::UpToDate {
                current: SemanticVersion::new(1, 3, 4),
                note: None,
            }
        );
    }

    #[test]
    fn verify_file_sha256_accepts_match_and_rejects_tampered_file() {
        let dir = std::env::temp_dir().join(format!("btscreen-upd-{}", Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        let file_path = dir.join("installer.exe");
        let payload = b"btScreen fake installer binary payload";
        fs::write(&file_path, payload).unwrap();

        let expected = sha256_hex(payload);
        let actual = verify_file_sha256(&file_path, &expected).expect("matching sha256");
        assert_eq!(actual, expected);

        let wrong = "00".repeat(32);
        let err = verify_file_sha256(&file_path, &wrong).unwrap_err();
        assert!(err.to_string().contains("SHA-256"));

        let _ = fs::remove_dir_all(dir);
    }
}
