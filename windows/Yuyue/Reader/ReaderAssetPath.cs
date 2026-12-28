namespace Yuyue.Reader;

/// <summary>
/// Resolves a request-relative asset path (from <c>/app/*</c> or <c>/fonts/*</c> URLs) under a
/// trusted root directory. Rejects empty paths, NUL/control characters, rooted paths, drive or
/// colon prefixes, and any <c>..</c> (or empty/<c>.</c>) segment so the result cannot escape the root.
/// </summary>
internal static class ReaderAssetPath
{
    public static bool TryResolve(string root, string? relative, out string fullPath)
    {
        fullPath = "";
        if (string.IsNullOrWhiteSpace(root)) return false;
        if (string.IsNullOrEmpty(relative)) return false;

        string normalized = relative.Replace('/', Path.DirectorySeparatorChar);
        if (Path.DirectorySeparatorChar != '\\')
            normalized = normalized.Replace('\\', Path.DirectorySeparatorChar);

        if (normalized.Length == 0) return false;
        foreach (char ch in normalized)
        {
            if (ch == '\0' || char.IsControl(ch)) return false;
            // A colon could address a drive (C:) or an NTFS stream; neither belongs in an asset path.
            if (ch == ':') return false;
        }
        if (Path.IsPathRooted(normalized)) return false;
        if (normalized[0] == Path.DirectorySeparatorChar || normalized[0] == Path.AltDirectorySeparatorChar)
            return false;

        foreach (string segment in normalized.Split(Path.DirectorySeparatorChar, StringSplitOptions.None))
        {
            if (segment.Length == 0 || segment == "." || segment == "..") return false;
        }

        string rootFull;
        string candidate;
        try
        {
            rootFull = Path.GetFullPath(root);
            rootFull = Path.TrimEndingDirectorySeparator(rootFull);
            candidate = Path.GetFullPath(Path.Combine(rootFull, normalized));
        }
        catch
        {
            return false;
        }

        string prefix = Path.EndsInDirectorySeparator(rootFull)
            ? rootFull
            : rootFull + Path.DirectorySeparatorChar;
        if (!candidate.Equals(rootFull, StringComparison.OrdinalIgnoreCase) &&
            !candidate.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            return false;

        fullPath = candidate;
        return true;
    }
}
