// Schema check of the copies `xlopt optimize` writes (ADR-0005): "no new errors compared with the source".
// Excel's own files do not pass the Open XML SDK validator either, so only the difference counts.
//
//   openxml-check <pairs.tsv> [--min <pairs that must be compared>]
//
// A line of pairs.tsv: source <tab> copy <tab> name of the book; paths are relative to the file.
// Exit 0: no new errors. 1: new errors, or a copy that does not open. 2: usage, or too few pairs compared.

using System.Text.RegularExpressions;
using DocumentFormat.OpenXml;
using DocumentFormat.OpenXml.Packaging;
using DocumentFormat.OpenXml.Validation;

if (args.Length is not (1 or 3) || (args.Length == 3 && args[1] != "--min"))
{
    Console.Error.WriteLine("usage: openxml-check <pairs.tsv> [--min <n>]");
    return 2;
}
var minimum = args.Length == 3 ? int.Parse(args[2]) : 1;
var folder = Path.GetDirectoryName(Path.GetFullPath(args[0]))!;

int compared = 0, skipped = 0, failed = 0, known = 0;
foreach (var line in File.ReadLines(args[0]).Where(line => line.Length > 0))
{
    var fields = line.Split('\t');
    var name = fields[2];
    var (source, sourceProblem) = Errors(Path.Combine(folder, fields[0]));
    if (source is null)
    {
        // nothing to compare with: the validator cannot read what we were given
        Console.WriteLine($"skipped {name}: the source does not open ({sourceProblem})");
        skipped++;
        continue;
    }
    var (copy, copyProblem) = Errors(Path.Combine(folder, fields[1]));
    compared++;
    if (copy is null)
    {
        Console.WriteLine($"FAILED {name}: the copy does not open ({copyProblem})");
        failed++;
        continue;
    }
    known += source.Values.Sum();
    var added = copy.Where(error => error.Value > source.GetValueOrDefault(error.Key)).ToList();
    if (added.Count == 0) continue;
    failed++;
    Console.WriteLine($"FAILED {name}: errors the source does not have");
    foreach (var (key, count) in added.Take(20))
        Console.WriteLine($"  {count - source.GetValueOrDefault(key)} × {key}");
}

Console.WriteLine($"compared {compared}, skipped {skipped}, failed {failed}; errors already in the sources: {known}");
if (failed > 0) return 1;
if (compared >= minimum) return 0;
Console.Error.WriteLine($"only {compared} pairs compared, {minimum} expected");
return 2;

// The errors of one book as a multiset, or null and the reason when it cannot be validated.
static (Dictionary<Key, int>?, string?) Errors(string path)
{
    try
    {
        using var document = SpreadsheetDocument.Open(path, false);
        // 0: all of them; a cut-off list would make the two sides incomparable
        var validator = new OpenXmlValidator(FileFormatVersions.Microsoft365) { MaxNumberOfErrors = 0 };
        var errors = new Dictionary<Key, int>();
        foreach (var error in validator.Validate(document))
        {
            var key = new Key(
                error.ErrorType.ToString(),
                error.Id ?? "",
                (error.Path?.PartUri ?? error.Part?.Uri)?.ToString() ?? "",
                // `row[5]/c[2]` shifts when rows and rules are removed: the indices are left out
                Patterns.Index().Replace(error.Path?.XPath ?? "", ""),
                Patterns.Reference().Replace(error.Description ?? "", "#"));
            errors[key] = errors.GetValueOrDefault(key) + 1;
        }
        return (errors, null);
    }
    catch (Exception exception)
    {
        return (null, $"{exception.GetType().Name}: {exception.Message}");
    }
}

record Key(string Type, string Id, string Part, string Path, string Description);

static partial class Patterns
{
    [GeneratedRegex(@"\[\d+\]")]
    public static partial Regex Index();

    // cell and area references: a `dimension` or `sqref` we change is quoted in descriptions
    [GeneratedRegex(@"\b\$?[A-Z]{1,3}\$?\d{1,7}(:\$?[A-Z]{1,3}\$?\d{1,7})?\b")]
    public static partial Regex Reference();
}
