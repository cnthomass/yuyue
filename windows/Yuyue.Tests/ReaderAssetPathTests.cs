using Xunit;
using Yuyue.Reader;

namespace Yuyue.Tests;

public sealed class ReaderAssetPathTests
{
    private static readonly string Root = Path.Combine(Path.GetTempPath(), "yuyue-reader-asset-tests");

    [Theory]
    [InlineData("reader.js")]
    [InlineData("reader.css")]
    [InlineData("sub/chunk.js")]
    [InlineData("fonts/custom-font.woff2")]
    public void AcceptsRelativeAssetPathsUnderRoot(string relative)
    {
        Assert.True(ReaderAssetPath.TryResolve(Root, relative, out string full));
        string expected = Path.GetFullPath(Path.Combine(Root, relative.Replace('/', Path.DirectorySeparatorChar)));
        Assert.Equal(expected, full);
        Assert.StartsWith(Path.GetFullPath(Root) + Path.DirectorySeparatorChar, full, StringComparison.OrdinalIgnoreCase);
    }

    [Theory]
    [InlineData("C:/Windows/win.ini")]
    [InlineData("C:\\Windows\\win.ini")]
    [InlineData("/Windows/win.ini")]
    [InlineData("\\Windows\\win.ini")]
    [InlineData("..\\..\\x")]
    [InlineData("foo/../../x")]
    [InlineData("foo\\..\\..\\x")]
    [InlineData("bad\0name")]
    [InlineData("\0")]
    [InlineData("")]
    [InlineData(".")]
    [InlineData("..")]
    [InlineData("foo//bar")]
    [InlineData("foo/.")]
    [InlineData("//server/share/x")]
    public void RejectsTraversalRootedAndControlPaths(string relative)
    {
        Assert.False(ReaderAssetPath.TryResolve(Root, relative, out _));
    }

    [Fact]
    public void RejectsEmptyRoot()
    {
        Assert.False(ReaderAssetPath.TryResolve("", "reader.js", out _));
        Assert.False(ReaderAssetPath.TryResolve("   ", "reader.js", out _));
    }
}
