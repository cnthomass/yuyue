using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Yuyue.Core;

namespace Yuyue.Speech;

public enum PokkaStateKind
{
    Idle,
    Downloading,
    Ready,
    Failed,
}

/// <summary>
/// Cross-platform pure-Rust offline multilingual neural TTS &amp; transcript-free local voice cloning
/// (<c>Pokka 1.1</c> via <c>pokka-core</c> inside <c>yuyue_core.dll</c>).
/// Works on both x64 and ARM64 Windows with automatic zero-SDK dynamic CUDA on NVIDIA x64 GPUs.
/// Supports dual tiers: Mini (~162 MB, 15 languages, 30 voices) and Standard (~497 MB, 25 languages incl. Cantonese, 40 voices).
/// </summary>
public sealed class PokkaVoiceModel
{
    public const string MiniModelName = "pokka-mini-1_1";
    public const string MiniArchiveName = "pokka-mini-1_1.zip";
    public const string MiniHfDir = "pokka-mini-q8";
    public const long MiniApproxBytes = 161_938_771L;
    public const int MiniTotalMb = 162;

    public const string StandardModelName = "pokka-standard-1_1";
    public const string StandardArchiveName = "pokka-standard-1_1.zip";
    public const string StandardHfDir = "pokka-q8";
    public const long StandardApproxBytes = 497_126_594L;
    public const int StandardTotalMb = 497;

    private static readonly Lazy<HashSet<string>> s_miniLanguages = new(() => LoadSupportedLanguages(PokkaTier.Mini));
    private static readonly Lazy<HashSet<string>> s_standardLanguages = new(() => LoadSupportedLanguages(PokkaTier.Standard));

    private static HashSet<string> LoadSupportedLanguages(PokkaTier tier)
    {
        try
        {
            var list = YuyueCoreMethods.PokkaSupportedLanguages(tier);
            if (list is { Length: > 0 })
                return new HashSet<string>(list, StringComparer.OrdinalIgnoreCase);
        }
        catch { }

        string[] fallback = tier == PokkaTier.Standard
            ? ["zh", "yue", "en", "ja", "ko", "fr", "de", "es", "it", "pt", "ru", "ar", "hi", "cs", "uk", "fa", "tr", "id", "pl", "nl", "vi", "sv", "ur", "th", "bn"]
            : ["zh", "en", "ja", "ko", "fr", "de", "es", "it", "pt", "ru", "ar", "hi", "cs", "uk", "fa"];
        return new HashSet<string>(fallback, StringComparer.OrdinalIgnoreCase);
    }

    private readonly string _dataDir;
    private readonly Action<PokkaTier>? _setPreferredTier;
    private readonly Action<string, string>? _applyPendingVoice;
    private readonly Dictionary<string, string> _pendingVoices = new(StringComparer.OrdinalIgnoreCase);
    private CancellationTokenSource? _downloadCts;
    private long _downloadRunId;
    private PokkaTier _preferredTier;
    private volatile bool _installedMiniCached;
    private volatile bool _installedStandardCached;
    private PokkaVoiceSpec[]? _miniSpeakersCached;
    private PokkaVoiceSpec[]? _standardSpeakersCached;

    public PokkaStateKind State { get; private set; } = PokkaStateKind.Idle;
    public PokkaTier? DownloadingTier { get; private set; }
    public double DownloadProgress { get; private set; }
    public string StatusMessage { get; private set; } = "";
    public PokkaCompute? LastCompute { get; internal set; }

    public string? ReadyOfflineVoice { get; private set; }

    public event Action? StateChanged;
    public event Action? Ready;

    public PokkaVoiceModel(
        string dataDir,
        Func<PokkaTier>? getPreferredTier = null,
        Action<PokkaTier>? setPreferredTier = null,
        Action<string, string>? applyPendingVoice = null)
    {
        _dataDir = dataDir;
        _setPreferredTier = setPreferredTier;
        _applyPendingVoice = applyPendingVoice;
        _preferredTier = getPreferredTier?.Invoke() ?? PokkaTier.Mini;
        RefreshState();
    }

    public static PokkaTier ParseTier(string? raw) =>
        string.Equals((raw ?? "").Trim(), "standard", StringComparison.OrdinalIgnoreCase)
            ? PokkaTier.Standard
            : PokkaTier.Mini;

    public static string TierKey(PokkaTier tier) =>
        tier == PokkaTier.Standard ? "standard" : "mini";

    public static string ModelFolderName(PokkaTier tier) =>
        tier == PokkaTier.Standard ? StandardModelName : MiniModelName;

    public static string ArchiveName(PokkaTier tier) =>
        tier == PokkaTier.Standard ? StandardArchiveName : MiniArchiveName;

    public static string HfDirName(PokkaTier tier) =>
        tier == PokkaTier.Standard ? StandardHfDir : MiniHfDir;

    public static long ApproxBytes(PokkaTier tier) =>
        tier == PokkaTier.Standard ? StandardApproxBytes : MiniApproxBytes;

    public static int ApproxMb(PokkaTier tier) =>
        tier == PokkaTier.Standard ? StandardTotalMb : MiniTotalMb;

    public static string HfFileUrl(PokkaTier tier, string relPath) =>
        $"https://huggingface.co/bgub/pokka/resolve/main/{HfDirName(tier)}/{relPath.TrimStart('/')}";

    public PokkaTier PreferredTier => _preferredTier;

    public void SetPreferredTier(PokkaTier tier)
    {
        if (_preferredTier == tier) return;
        _preferredTier = tier;
        try { _setPreferredTier?.Invoke(tier); } catch { }
        RefreshState();
        Notify();
    }

    public string ModelDir(PokkaTier tier) => Path.Combine(_dataDir, "models", ModelFolderName(tier));

    public bool IsInstalled(PokkaTier tier)
    {
        if (tier == PokkaTier.Standard ? _installedStandardCached : _installedMiniCached)
            return true;

        string dir = ModelDir(tier);
        bool ok = CheckTierInstalled(dir, tier);
        if (ok)
        {
            if (tier == PokkaTier.Standard) _installedStandardCached = true;
            else _installedMiniCached = true;
        }
        return ok;
    }

    private static bool CheckTierInstalled(string dir, PokkaTier tier)
    {
        if (!Directory.Exists(dir)) return false;
        try
        {
            return YuyueCoreMethods.PokkaTierInstalled(dir, tier);
        }
        catch
        {
            return File.Exists(Path.Combine(dir, "model.safetensors"))
                && File.Exists(Path.Combine(dir, "config.json"))
                && File.Exists(Path.Combine(dir, "tokenizer-v5.json"));
        }
    }

    public bool IsAnyInstalled => IsInstalled(PokkaTier.Standard) || IsInstalled(PokkaTier.Mini);

    /// <summary>
    /// Active installed tier: honors <see cref="PreferredTier"/> when installed, otherwise prefers
    /// installed <see cref="PokkaTier.Standard"/> over <see cref="PokkaTier.Mini"/>.
    /// </summary>
    public PokkaTier? ActiveTier
    {
        get
        {
            if (IsInstalled(_preferredTier)) return _preferredTier;
            if (IsInstalled(PokkaTier.Standard)) return PokkaTier.Standard;
            if (IsInstalled(PokkaTier.Mini)) return PokkaTier.Mini;
            return null;
        }
    }

    public bool IsReadyToSpeak => ActiveTier is not null;

    public bool IsDownloading(PokkaTier tier) =>
        State == PokkaStateKind.Downloading && DownloadingTier == tier;

    public PokkaTier? InstalledTierForLanguage(string? language)
    {
        if (ActiveTier is { } active && SupportsLanguage(language, active))
            return active;
        if (IsInstalled(PokkaTier.Standard) && SupportsLanguage(language, PokkaTier.Standard))
            return PokkaTier.Standard;
        if (IsInstalled(PokkaTier.Mini) && SupportsLanguage(language, PokkaTier.Mini))
            return PokkaTier.Mini;
        return null;
    }

    public static bool SupportsLanguage(string? language, PokkaTier tier)
    {
        string norm = (language ?? "").Trim().Replace('_', '-').ToLowerInvariant();
        if (string.IsNullOrEmpty(norm)) return false;
        if (norm == "yue"
            || norm.StartsWith("yue-", StringComparison.Ordinal)
            || norm == "zh-hk"
            || norm.StartsWith("zh-hk-", StringComparison.Ordinal)
            || norm == "zh-mo"
            || norm.StartsWith("zh-mo-", StringComparison.Ordinal)
            || norm == "zh-yue"
            || norm.StartsWith("zh-yue-", StringComparison.Ordinal))
        {
            return tier == PokkaTier.Standard;
        }
        int sep = norm.IndexOf('-');
        string primary = sep > 0 ? norm[..sep] : norm;
        string canonical = primary switch
        {
            "cmn" => "zh",
            "jp" => "ja",
            _ => primary,
        };
        var langs = tier == PokkaTier.Standard ? s_standardLanguages.Value : s_miniLanguages.Value;
        return langs.Contains(canonical);
    }

    public bool SupportsLanguage(string? language) =>
        InstalledTierForLanguage(language) is not null;

    public static string NormalizeLanguage(string? language)
    {
        string raw = string.IsNullOrWhiteSpace(language) ? "zh" : language.Trim();
        try
        {
            return YuyueCoreMethods.PokkaNormalizeLanguage(raw);
        }
        catch
        {
            return NormalizeLanguageFallback(raw);
        }
    }

    private static string NormalizeLanguageFallback(string raw)
    {
        string norm = raw.Trim().Replace('_', '-').ToLowerInvariant();
        if (string.IsNullOrEmpty(norm)) return "zh";
        if (norm == "yue"
            || norm.StartsWith("yue-", StringComparison.Ordinal)
            || norm == "zh-hk"
            || norm.StartsWith("zh-hk-", StringComparison.Ordinal)
            || norm == "zh-mo"
            || norm.StartsWith("zh-mo-", StringComparison.Ordinal)
            || norm == "zh-yue"
            || norm.StartsWith("zh-yue-", StringComparison.Ordinal))
            return "yue";
        if (norm == "en-gb" || norm.StartsWith("en-gb-", StringComparison.Ordinal)) return "en-GB";
        if (norm == "en-au" || norm.StartsWith("en-au-", StringComparison.Ordinal)) return "en-AU";
        if (norm == "pt-br" || norm.StartsWith("pt-br-", StringComparison.Ordinal)) return "pt-BR";
        if (norm == "pt-pt" || norm.StartsWith("pt-pt-", StringComparison.Ordinal)) return "pt-PT";
        if (norm == "ar-eg" || norm.StartsWith("ar-eg-", StringComparison.Ordinal)) return "ar-EG";
        if (norm == "ar-lev" || norm.StartsWith("ar-lev-", StringComparison.Ordinal)
            || norm is "ar-lb" or "ar-sy" or "ar-jo" or "ar-ps")
            return "ar-LEV";
        if (norm == "ar-glf" || norm.StartsWith("ar-glf-", StringComparison.Ordinal)
            || norm is "ar-sa" or "ar-ae" or "ar-kw" or "ar-qa")
            return "ar-GLF";
        if (norm == "ar-mag" || norm.StartsWith("ar-mag-", StringComparison.Ordinal)
            || norm is "ar-ma" or "ar-dz" or "ar-tn")
            return "ar-MAG";

        int sep = norm.IndexOf('-');
        string primary = sep > 0 ? norm[..sep] : norm;
        return primary switch
        {
            "zh" or "cmn" => "zh",
            "en" => "en-US",
            "ja" or "jp" => "ja",
            "ko" => "ko",
            "fr" => "fr",
            "de" => "de",
            "es" => "es",
            "it" => "it",
            "pt" => "pt",
            "ru" => "ru",
            "ar" => "ar-MSA",
            "hi" => "hi",
            "cs" => "cs",
            "uk" => "uk",
            "fa" => "fa",
            "tr" => "tr",
            "id" => "id",
            "pl" => "pl",
            "nl" => "nl",
            "vi" => "vi",
            "sv" => "sv",
            "ur" => "ur",
            "th" => "th",
            "bn" => "bn",
            _ => "en-US",
        };
    }

    public static string PrimaryLanguage(string? language)
    {
        string norm = NormalizeLanguage(language);
        int sep = norm.IndexOf('-');
        return (sep > 0 ? norm[..sep] : norm).ToLowerInvariant();
    }

    public void RefreshState()
    {
        _installedMiniCached = false;
        _installedStandardCached = false;
        bool miniOk = IsInstalled(PokkaTier.Mini);
        bool stdOk = IsInstalled(PokkaTier.Standard);

        if (State != PokkaStateKind.Downloading)
        {
            if (ActiveTier is { } active)
            {
                State = PokkaStateKind.Ready;
                DownloadProgress = 1.0;
                int count = GetAllSpeakers(active).Count;
                StatusMessage = active == PokkaTier.Standard
                    ? $"已就绪（标准版 · {count} 个 25 语离线音色）"
                    : $"已就绪（精简版 · {count} 个 15 语离线音色）";
            }
            else if (!miniOk && !stdOk)
            {
                State = PokkaStateKind.Idle;
                DownloadProgress = 0;
                StatusMessage = "";
            }
        }
    }

    public IReadOnlyList<PokkaVoiceSpec> GetAllSpeakers(PokkaTier? tier = null)
    {
        PokkaTier target = tier ?? ActiveTier ?? _preferredTier;
        var cached = target == PokkaTier.Standard ? _standardSpeakersCached : _miniSpeakersCached;
        if (cached is not null) return cached;

        try
        {
            var list = YuyueCoreMethods.PokkaBuiltinVoices(target);
            if (list is { Length: > 0 })
            {
                if (target == PokkaTier.Standard) _standardSpeakersCached = list;
                else _miniSpeakersCached = list;
                return list;
            }
        }
        catch { }

        return Array.Empty<PokkaVoiceSpec>();
    }

    public IReadOnlyList<PokkaVoiceSpec> GetSpeakers(string? language, PokkaTier? tier = null)
    {
        PokkaTier target = tier ?? InstalledTierForLanguage(language) ?? ActiveTier ?? _preferredTier;
        var all = GetAllSpeakers(target);
        if (string.IsNullOrWhiteSpace(language)) return all;
        if (!SupportsLanguage(language, target)) return Array.Empty<PokkaVoiceSpec>();
        string want = PrimaryLanguage(language);
        return all.Where(s => string.Equals(s.Lang, want, StringComparison.OrdinalIgnoreCase)).ToArray();
    }

    public PokkaVoiceSpec? DefaultNarrator(string? language)
    {
        if (!IsReadyToSpeak) return null;
        PokkaTier? tier = InstalledTierForLanguage(language);
        if (tier is null) return null;
        var list = GetSpeakers(language, tier.Value);
        if (list.Count == 0) return null;

        string norm = NormalizeLanguage(language);
        if (norm.Contains('-', StringComparison.Ordinal))
        {
            var varietyNarrator = list.FirstOrDefault(s =>
                string.Equals(s.Variety, norm, StringComparison.OrdinalIgnoreCase) && s.Narrator);
            if (varietyNarrator is not null) return varietyNarrator;

            var varietyAny = list.FirstOrDefault(s =>
                string.Equals(s.Variety, norm, StringComparison.OrdinalIgnoreCase));
            if (varietyAny is not null) return varietyAny;
        }
        return list.FirstOrDefault(s => s.Narrator) ?? list[0];
    }

    public PokkaVoiceSpec? FindSpeaker(string? id)
    {
        if (string.IsNullOrWhiteSpace(id) || !id.StartsWith("pokka.", StringComparison.Ordinal)) return null;
        if (ActiveTier is { } act)
        {
            var hit = GetAllSpeakers(act).FirstOrDefault(s => string.Equals(s.Id, id, StringComparison.Ordinal));
            if (hit is not null) return hit;
        }
        return GetAllSpeakers(PokkaTier.Standard).FirstOrDefault(s => string.Equals(s.Id, id, StringComparison.Ordinal));
    }

    public PokkaVoiceSpec? FindSpeakerInInstalledTiers(string? id, out PokkaTier resolvedTier)
    {
        resolvedTier = _preferredTier;
        if (string.IsNullOrWhiteSpace(id) || !id.StartsWith("pokka.", StringComparison.Ordinal)) return null;

        if (ActiveTier is { } act)
        {
            var hit = GetAllSpeakers(act).FirstOrDefault(s => string.Equals(s.Id, id, StringComparison.Ordinal));
            if (hit is not null)
            {
                resolvedTier = act;
                return hit;
            }
        }
        if (IsInstalled(PokkaTier.Standard))
        {
            var hit = GetAllSpeakers(PokkaTier.Standard).FirstOrDefault(s => string.Equals(s.Id, id, StringComparison.Ordinal));
            if (hit is not null)
            {
                resolvedTier = PokkaTier.Standard;
                return hit;
            }
        }
        if (IsInstalled(PokkaTier.Mini))
        {
            var hit = GetAllSpeakers(PokkaTier.Mini).FirstOrDefault(s => string.Equals(s.Id, id, StringComparison.Ordinal));
            if (hit is not null)
            {
                resolvedTier = PokkaTier.Mini;
                return hit;
            }
        }
        return null;
    }

    public void QueueSelection(string voiceId, string languageKey = "zh")
    {
        if (string.IsNullOrWhiteSpace(voiceId)) return;
        lock (_pendingVoices) _pendingVoices[languageKey] = voiceId;
        if (State is PokkaStateKind.Idle or PokkaStateKind.Failed)
            _ = DownloadAsync();
        else
            Notify();
    }

    public async Task DownloadAsync(PokkaTier? tier = null)
    {
        if (State == PokkaStateKind.Downloading) return;
        PokkaTier target = tier ?? _preferredTier;
        if (_preferredTier != target)
        {
            _preferredTier = target;
            try { _setPreferredTier?.Invoke(target); } catch { }
        }

        RefreshState();
        if (IsInstalled(target))
        {
            ApplyPendingVoices();
            Notify();
            Ready?.Invoke();
            return;
        }

        _downloadCts?.Cancel();
        _downloadCts = new CancellationTokenSource();
        var ct = _downloadCts.Token;
        long runId = Interlocked.Increment(ref _downloadRunId);

        State = PokkaStateKind.Downloading;
        DownloadingTier = target;
        DownloadProgress = 0.0;
        StatusMessage = target == PokkaTier.Standard
            ? "正在连接 Pokka 标准版语音包下载源…"
            : "正在连接 Pokka 精简版语音包下载源…";
        Notify();

        try
        {
            string modelsRoot = Path.Combine(_dataDir, "models");
            Directory.CreateDirectory(modelsRoot);

            long approxBytes = ApproxBytes(target);
            try
            {
                string? root = Path.GetPathRoot(Path.GetFullPath(modelsRoot));
                if (!string.IsNullOrEmpty(root))
                {
                    var drive = new DriveInfo(root);
                    long neededBytes = approxBytes + (approxBytes / 2);
                    if (drive.IsReady && drive.AvailableFreeSpace < neededBytes)
                        throw new UserFacingException($"存储空间不足，下载 Pokka 离线语音需要约 {Math.Ceiling(neededBytes / (1024.0 * 1024.0))} MB 可用空间");
                }
            }
            catch (UserFacingException) { throw; }
            catch { }

            string targetDir = ModelDir(target);
            bool installedFromArchive = await TryDownloadAndUnpackArchiveAsync(modelsRoot, targetDir, target, runId, ct);

            if (!installedFromArchive)
            {
                ct.ThrowIfCancellationRequested();
                await DownloadManifestFilesAsync(targetDir, target, runId, ct);
            }

            _installedMiniCached = false;
            _installedStandardCached = false;
            if (!IsInstalled(target))
                throw new UserFacingException("Pokka 离线语音文件不完整，请重新下载");

            DownloadingTier = null;
            State = PokkaStateKind.Ready;
            DownloadProgress = 1.0;
            RefreshState();
            ApplyPendingVoices();
            Notify();
            Ready?.Invoke();
        }
        catch (OperationCanceledException)
        {
            DownloadingTier = null;
            State = IsAnyInstalled ? PokkaStateKind.Ready : PokkaStateKind.Idle;
            DownloadProgress = IsAnyInstalled ? 1.0 : 0.0;
            StatusMessage = "已取消下载";
            RefreshState();
            Notify();
        }
        catch (Exception ex)
        {
            DownloadingTier = null;
            State = PokkaStateKind.Failed;
            StatusMessage = UserErrorFormatter.Format(ex, "Pokka 离线语音下载失败，请检查网络后重试");
            Notify();
        }
    }

    private async Task<bool> TryDownloadAndUnpackArchiveAsync(
        string modelsRoot,
        string targetDir,
        PokkaTier target,
        long runId,
        CancellationToken ct)
    {
        string folderName = ModelFolderName(target);
        string archiveName = ArchiveName(target);
        string hfDir = HfDirName(target);
        long approxBytes = ApproxBytes(target);
        string tmpZip = Path.Combine(modelsRoot, $".{folderName}.zip.part");
        string unpackDir = Path.Combine(modelsRoot, $".unpack-{folderName}");
        var archiveUrls = ModelDownload.CandidateUrls(archiveName);

        try
        {
            await ModelDownload.DownloadWithResumeAsync(
                archiveUrls,
                tmpZip,
                expectedBytes: 0,
                expectedBlake3: null,
                (done, total) => ReportProgress(runId, done, total > 0 ? total : approxBytes, target),
                ct);

            StatusMessage = "正在解压 Pokka 离线语音…";
            Notify();

            bool ok = await Task.Run(() =>
            {
                if (Directory.Exists(unpackDir)) Directory.Delete(unpackDir, true);
                YuyueCoreMethods.UnpackModel(tmpZip, unpackDir);
                string? src = null;
                foreach (string candidate in new[]
                {
                    Path.Combine(unpackDir, folderName),
                    Path.Combine(unpackDir, hfDir),
                    unpackDir,
                })
                {
                    if (YuyueCoreMethods.PokkaTierInstalled(candidate, target))
                    {
                        src = candidate;
                        break;
                    }
                }
                if (src is null) return false;

                PokkaEngineHost.Instance.CloseSession();
                if (Directory.Exists(targetDir)) Directory.Delete(targetDir, true);
                Directory.Move(src, targetDir);
                return YuyueCoreMethods.PokkaTierInstalled(targetDir, target);
            }, ct);

            try { if (File.Exists(tmpZip)) File.Delete(tmpZip); } catch { }
            return ok;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch
        {
            // Release zip unavailable (e.g. 404) or unpack failed — clean temp files and fall back to per-file manifest download.
            try { if (File.Exists(tmpZip)) File.Delete(tmpZip); } catch { }
            return false;
        }
        finally
        {
            try { if (Directory.Exists(unpackDir)) Directory.Delete(unpackDir, true); } catch { }
        }
    }

    private async Task DownloadManifestFilesAsync(
        string targetDir,
        PokkaTier target,
        long runId,
        CancellationToken ct)
    {
        PokkaManifestFile[] files = YuyueCoreMethods.PokkaTierFiles(target);
        if (files is null || files.Length == 0)
            throw new UserFacingException("无法读取 Pokka 模型文件清单");

        Directory.CreateDirectory(targetDir);
        long totalBytes = 0;
        foreach (var f in files) totalBytes += (long)f.SizeBytes;
        if (totalBytes <= 0) totalBytes = ApproxBytes(target);

        var pending = new List<PokkaManifestFile>(files.Length);
        long completedBytes = 0;

        foreach (var f in files)
        {
            ct.ThrowIfCancellationRequested();
            string destPath = Path.Combine(targetDir, f.RelPath.Replace('/', Path.DirectorySeparatorChar));
            long expectedSize = (long)f.SizeBytes;
            string digest = "sha256:" + f.Sha256;
            if (File.Exists(destPath)
                && new FileInfo(destPath).Length == expectedSize
                && await ModelDownload.MatchesDigestAsync(destPath, digest, expectedSize, ct))
            {
                completedBytes += expectedSize;
            }
            else
            {
                pending.Add(f);
            }
        }

        if (completedBytes > 0)
            ReportProgress(runId, completedBytes, totalBytes, target);

        foreach (var f in pending)
        {
            ct.ThrowIfCancellationRequested();
            string destPath = Path.Combine(targetDir, f.RelPath.Replace('/', Path.DirectorySeparatorChar));
            string? parent = Path.GetDirectoryName(destPath);
            if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);

            string partPath = destPath + ".part";
            long expectedSize = (long)f.SizeBytes;
            string digest = "sha256:" + f.Sha256;
            var urls = ModelDownload.HuggingFaceFallbackUrls(HfFileUrl(target, f.RelPath));
            long baseBytes = completedBytes;

            await ModelDownload.DownloadWithResumeAsync(
                urls,
                partPath,
                expectedSize,
                digest,
                (done, _) => ReportProgress(runId, baseBytes + Math.Min(done, expectedSize), totalBytes, target),
                ct);

            File.Move(partPath, destPath, overwrite: true);
            completedBytes += expectedSize;
            ReportProgress(runId, completedBytes, totalBytes, target);
        }
    }

    public void CancelDownload()
    {
        try { _downloadCts?.Cancel(); } catch { }
    }

    public void DeleteInstalledModel(PokkaTier? tier = null)
    {
        if (tier is null || DownloadingTier == tier)
            CancelDownload();

        PokkaEngineHost.Instance.CloseSession();

        PokkaTier[] toDelete = tier is { } single ? [single] : [PokkaTier.Mini, PokkaTier.Standard];
        foreach (var t in toDelete)
        {
            string dir = ModelDir(t);
            try { if (Directory.Exists(dir)) Directory.Delete(dir, true); } catch { }
            try
            {
                string part = Path.Combine(_dataDir, "models", $".{ModelFolderName(t)}.zip.part");
                if (File.Exists(part)) File.Delete(part);
            }
            catch { }
        }

        _installedMiniCached = false;
        _installedStandardCached = false;

        if (!IsAnyInstalled)
        {
            try
            {
                string cacheDir = Path.Combine(_dataDir, "cache", "pokka");
                if (Directory.Exists(cacheDir)) Directory.Delete(cacheDir, true);
            }
            catch { }
            ReadyOfflineVoice = null;
        }

        RefreshState();
        Notify();
    }

    public void AcceptReadyOfflineVoice()
    {
        ReadyOfflineVoice = null;
        FlushPendingVoicesImmediate();
        Notify();
    }

    public void DismissReadyOfflineVoice()
    {
        ReadyOfflineVoice = null;
        lock (_pendingVoices) _pendingVoices.Clear();
        Notify();
    }

    internal void FlushDeferredVoiceIfIdle()
    {
        if (AudioPlayer.IsAnyActivelyPlaying || !IsReadyToSpeak) return;
        bool hadPending;
        lock (_pendingVoices) hadPending = _pendingVoices.Count > 0;
        if (hadPending)
        {
            ReadyOfflineVoice = null;
            FlushPendingVoicesImmediate();
        }
    }

    private void ApplyPendingVoices()
    {
        if (AudioPlayer.IsAnyActivelyPlaying)
        {
            string? candidate = null;
            lock (_pendingVoices)
            {
                candidate = _pendingVoices.Values.FirstOrDefault(v => !string.IsNullOrWhiteSpace(v));
            }
            ReadyOfflineVoice = candidate ?? DefaultNarrator("zh")?.Id ?? "pokka.zh";
            return;
        }
        ReadyOfflineVoice = null;
        FlushPendingVoicesImmediate();
    }

    private void FlushPendingVoicesImmediate()
    {
        KeyValuePair<string, string>[] items;
        lock (_pendingVoices)
        {
            items = _pendingVoices.ToArray();
            _pendingVoices.Clear();
        }
        foreach (var kv in items)
        {
            try { _applyPendingVoice?.Invoke(kv.Key, kv.Value); } catch { }
        }
    }

    private void ReportProgress(long runId, long downloaded, long total, PokkaTier tier)
    {
        if (total <= 0 || Interlocked.Read(ref _downloadRunId) != runId || State != PokkaStateKind.Downloading) return;
        double p = Math.Clamp((double)downloaded / total, 0.0, 0.99);
        if (Math.Abs(p - DownloadProgress) >= 0.01)
        {
            DownloadProgress = p;
            string tierName = tier == PokkaTier.Standard ? "标准版" : "精简版";
            StatusMessage = $"正在下载 Pokka {tierName}离线语音… {(int)Math.Round(p * 100)}%";
            Notify();
        }
    }

    private void Notify() => StateChanged?.Invoke();
}

/// <summary>
/// Serialized native <see cref="PokkaEngine"/> host, sentence-level WAV cache (24 kHz mono),
/// and transcript-free local voice cloning (<c>clones/&lt;cardId&gt;/pokka.pkv</c>).
/// </summary>
public sealed class PokkaEngineHost : IDisposable
{
    public const int SampleRate = 24_000;
    private const string CacheVersion = "pokka-1_1-v1";
    private const long MaxCacheBytes = 180L * 1024L * 1024L;

    public static PokkaEngineHost Instance { get; } = new();

    private readonly SemaphoreSlim _inferGate = new(1, 1);
    private string? _heldDir;
    private PokkaEngine? _heldEngine;
    private int _writesSinceTrim;

    private PokkaEngineHost() { }

    public static string ClonedVoicePath(string dataDir, string cardId) =>
        Path.Combine(dataDir, "clones", cardId, "pokka.pkv");

    public static bool HasLocalPokkaVoice(string dataDir, string cardId)
    {
        if (string.IsNullOrWhiteSpace(dataDir) || string.IsNullOrWhiteSpace(cardId)) return false;
        string path = ClonedVoicePath(dataDir, cardId);
        try
        {
            return File.Exists(path) && new FileInfo(path).Length > 8;
        }
        catch
        {
            return false;
        }
    }

    public void CloseSession()
    {
        _inferGate.Wait();
        try
        {
            if (_heldEngine is not null)
            {
                try { _heldEngine.Cancel(); } catch { }
                try { _heldEngine.Dispose(); } catch { }
                _heldEngine = null;
            }
            _heldDir = null;
        }
        finally { _inferGate.Release(); }
    }

    public void Dispose()
    {
        CloseSession();
        _inferGate.Dispose();
    }

    public Task<byte[]?> SynthesizeWavAsync(
        PokkaVoiceModel model,
        string dataDir,
        PokkaVoiceSpec speaker,
        string text,
        string language,
        CancellationToken ct = default)
    {
        string lang = string.IsNullOrWhiteSpace(language)
            ? (!string.IsNullOrWhiteSpace(speaker.Variety) ? speaker.Variety : speaker.Lang)
            : language;
        PokkaTier? requiredTier = speaker.Mini ? null : PokkaTier.Standard;
        return SynthesizeCoreWavAsync(
            model,
            dataDir,
            voiceRef: speaker.VoiceKey,
            cacheVoiceKey: speaker.Id,
            text: text,
            language: lang,
            requiredTier: requiredTier,
            ct: ct);
    }

    public Task<byte[]?> SynthesizeClonedWavAsync(
        PokkaVoiceModel model,
        string dataDir,
        string cardId,
        string text,
        string language,
        CancellationToken ct = default)
    {
        string pkvPath = ClonedVoicePath(dataDir, cardId);
        if (!HasLocalPokkaVoice(dataDir, cardId))
            return Task.FromResult<byte[]?>(null);

        long stamp = 0;
        try { stamp = File.GetLastWriteTimeUtc(pkvPath).Ticks; } catch { }
        return SynthesizeCoreWavAsync(
            model,
            dataDir,
            voiceRef: pkvPath,
            cacheVoiceKey: $"pkv:{cardId}:{stamp}",
            text: text,
            language: string.IsNullOrWhiteSpace(language) ? "zh" : language,
            requiredTier: null,
            ct: ct);
    }

    /// <summary>
    /// Compiles a local reference clip into <c>clones/&lt;cardId&gt;/pokka.pkv</c> without requiring a transcript.
    /// Returns the VAD-packed active speech duration in milliseconds.
    /// </summary>
    public async Task<uint> CompileClonedVoiceAsync(
        PokkaVoiceModel model,
        string dataDir,
        string cardId,
        float[] samples,
        uint sampleRate = SampleRate,
        CancellationToken ct = default)
    {
        if (samples is null || samples.Length == 0)
            throw new UserFacingException("参考录音为空，请重新录制");

        PokkaTier? tier = model.ActiveTier;
        if (tier is null)
            throw new UserFacingException("请先在「设置 · 朗读」中下载 Pokka 离线语音模型");

        string outPath = ClonedVoicePath(dataDir, cardId);
        string? parent = Path.GetDirectoryName(outPath);
        if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);

        await _inferGate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            return await Task.Run(() =>
            {
                ct.ThrowIfCancellationRequested();
                var engine = EnsureLoaded(model, tier.Value)
                    ?? throw new UserFacingException("Pokka 离线语音模型未就绪，请检查模型文件");
                try
                {
                    return engine.CreateVoice(samples: samples, sampleRate: sampleRate, outPath: outPath);
                }
                catch (PokkaException.Failed ex) when (ex.kind == PokkaErrorKind.InvalidVoice)
                {
                    throw new UserFacingException("参考录音有效人声过短（需至少 0.5 秒清晰人声），请重新录制", ex);
                }
            }, ct).ConfigureAwait(false);
        }
        finally
        {
            _inferGate.Release();
        }
    }

    private async Task<byte[]?> SynthesizeCoreWavAsync(
        PokkaVoiceModel model,
        string dataDir,
        string voiceRef,
        string cacheVoiceKey,
        string text,
        string language,
        PokkaTier? requiredTier,
        CancellationToken ct)
    {
        string plain = CardVoiceEngine.PlainSpokenText(text);
        if (!plain.Any(char.IsLetterOrDigit)) return null;
        if (!model.IsReadyToSpeak) return null;

        string targetLang = PokkaVoiceModel.NormalizeLanguage(language);
        PokkaTier useTier;
        if (requiredTier == PokkaTier.Standard)
        {
            if (!model.IsInstalled(PokkaTier.Standard))
                throw new UserFacingException("该音色需要 Pokka 标准版（约 497 MB），请在「设置 · 朗读」中下载标准版");
            useTier = PokkaTier.Standard;
        }
        else
        {
            PokkaTier? resolved = model.InstalledTierForLanguage(targetLang);
            if (resolved is null)
            {
                if (PokkaVoiceModel.SupportsLanguage(targetLang, PokkaTier.Standard))
                    throw new UserFacingException("当前语种需要 Pokka 标准版（约 497 MB），请在「设置 · 朗读」中下载标准版");
                throw new UserFacingException("当前离线语音暂不支持该语种，请更换音色");
            }
            useTier = resolved.Value;
        }

        string tierKey = PokkaVoiceModel.TierKey(useTier);
        string cachePath = GetCacheFilePath(dataDir, tierKey, cacheVoiceKey, targetLang, plain);
        if (File.Exists(cachePath))
        {
            try
            {
                byte[] cached = await File.ReadAllBytesAsync(cachePath, ct).ConfigureAwait(false);
                if (cached.Length > 44)
                {
                    _ = Task.Run(() => { try { File.SetLastWriteTimeUtc(cachePath, DateTime.UtcNow); } catch { } });
                    return cached;
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }

        byte[]? synthesized = null;
        await _inferGate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            synthesized = await Task.Run(() =>
            {
                ct.ThrowIfCancellationRequested();
                var engine = EnsureLoaded(model, useTier);
                if (engine is null) return null;
                if (!engine.SupportsLanguage(targetLang))
                    throw new UserFacingException("当前语种需要 Pokka 标准版（约 497 MB），请在「设置 · 朗读」中下载标准版");

                using var registration = ct.Register(() =>
                {
                    try { engine.Cancel(); } catch { }
                });
                PokkaAudio audio;
                try
                {
                    audio = engine.Synthesize(
                        voiceRef: voiceRef,
                        text: plain,
                        textLang: targetLang,
                        seed: 0UL);
                }
                catch (PokkaException.Failed ex) when (ex.kind == PokkaErrorKind.Cancelled || ct.IsCancellationRequested)
                {
                    throw new OperationCanceledException(ct);
                }
                catch (PokkaException.Failed ex) when (ex.kind == PokkaErrorKind.UnsupportedLanguage)
                {
                    throw new UserFacingException("当前语种需要 Pokka 标准版（约 497 MB），请在「设置 · 朗读」中下载标准版", ex);
                }

                ct.ThrowIfCancellationRequested();
                model.LastCompute = audio.Compute;
                if (audio.Samples is null || audio.Samples.Length == 0) return null;
                int rate = audio.SampleRate > 0 ? (int)audio.SampleRate : SampleRate;
                return EncodeWavMono16(audio.Samples, rate);
            }, ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException) { throw; }
        catch (UserFacingException) { throw; }
        catch when (ct.IsCancellationRequested) { throw new OperationCanceledException(ct); }
        finally { _inferGate.Release(); }

        ct.ThrowIfCancellationRequested();
        if (synthesized is not null)
        {
            byte[] toCache = synthesized;
            _ = Task.Run(() => TryWriteCache(cachePath, toCache));
        }
        return synthesized;
    }

    private PokkaEngine? EnsureLoaded(PokkaVoiceModel model, PokkaTier tier)
    {
        string dir = model.ModelDir(tier);
        if (_heldEngine is not null && string.Equals(_heldDir, dir, StringComparison.OrdinalIgnoreCase))
            return _heldEngine;
        if (!model.IsInstalled(tier)) return null;

        if (_heldEngine is not null)
        {
            try { _heldEngine.Cancel(); } catch { }
            try { _heldEngine.Dispose(); } catch { }
            _heldEngine = null;
        }
        _heldDir = null;

        var opened = PokkaEngine.Open(bundleDir: dir);
        _ = opened.Tier();
        model.LastCompute = opened.ComputeBackend();
        _heldEngine = opened;
        _heldDir = dir;
        return _heldEngine;
    }

    private static byte[] EncodeWavMono16(float[] samples, int sampleRate)
    {
        int dataBytes = samples.Length * 2;
        using var ms = new MemoryStream(44 + dataBytes);
        using var bw = new BinaryWriter(ms, Encoding.ASCII, leaveOpen: true);
        bw.Write("RIFF"u8);
        bw.Write(36 + dataBytes);
        bw.Write("WAVE"u8);
        bw.Write("fmt "u8);
        bw.Write(16);
        bw.Write((short)1);
        bw.Write((short)1);
        bw.Write(sampleRate);
        bw.Write(sampleRate * 2);
        bw.Write((short)2);
        bw.Write((short)16);
        bw.Write("data"u8);
        bw.Write(dataBytes);
        for (int i = 0; i < samples.Length; i++)
        {
            float clamped = Math.Clamp(samples[i], -1f, 1f);
            bw.Write((short)(clamped * 32767f));
        }
        return ms.ToArray();
    }

    private static string GetCacheFilePath(string dataDir, string tierKey, string voiceKey, string language, string text)
    {
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes($"{CacheVersion}|{tierKey}|{voiceKey}|{language}|{text}"));
        string hex = Convert.ToHexString(hash.AsSpan(0, 16)).ToLowerInvariant();
        return Path.Combine(dataDir, "cache", "pokka", $"{hex}.wav");
    }

    private void TryWriteCache(string cachePath, byte[] wavBytes)
    {
        try
        {
            string? dir = Path.GetDirectoryName(cachePath);
            if (string.IsNullOrEmpty(dir)) return;
            Directory.CreateDirectory(dir);
            if (!File.Exists(cachePath))
            {
                string tmp = cachePath + ".tmp";
                File.WriteAllBytes(tmp, wavBytes);
                File.Move(tmp, cachePath, overwrite: true);
            }
            if (Interlocked.Increment(ref _writesSinceTrim) % 24 == 0)
            {
                TrimCacheFolder(dir, MaxCacheBytes);
            }
        }
        catch { }
    }

    private static void TrimCacheFolder(string dir, long maxBytes)
    {
        try
        {
            var files = new DirectoryInfo(dir).GetFiles("*.wav")
                .OrderByDescending(f => f.LastWriteTimeUtc)
                .ToArray();
            long acc = 0;
            foreach (var f in files)
            {
                acc += f.Length;
                if (acc > maxBytes)
                {
                    try { f.Delete(); } catch { }
                }
            }
        }
        catch { }
    }
}
