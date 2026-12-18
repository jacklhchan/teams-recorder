using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

internal static class AccountConsent
{
    // Only an unambiguous address can identify a reusable approval.
    public static string? Fingerprint(string? label)
    {
        if (string.IsNullOrWhiteSpace(label)) return null;
        var matches = Regex.Matches(label, @"(?<![^\s(<])([A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,})(?=$|[\s)>])");
        if (matches.Count != 1) return null;
        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(matches[0].Value.ToLowerInvariant())));
    }

    public static bool Matches(string? saved, string? label) =>
        saved is { Length: 64 } && saved == Fingerprint(label);
}
