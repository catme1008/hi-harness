using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Media.Imaging;

namespace HH.Desktop.Windows;

internal sealed class PetAppearance
{
    internal sealed record Frame(BitmapSource Image, int Ms);
    private sealed record Motion(Frame[][] Sequences, int? Selection);
    private readonly Dictionary<string, Motion> clips;
    private readonly Dictionary<string, (long Since, int Index)> choices = new();
    internal JsonElement Item { get; }
    internal BitmapSource[]? LookDirections { get; }
    internal BitmapSource? LookForwardFrame { get; }
    internal Frame[]? LookForwardAnimation { get; }

    private PetAppearance(JsonElement item, Dictionary<string, BitmapSource[]> sheets, Frame[]? lookForwardAnimation = null)
    {
        Item = item;
        var definition = item.GetProperty("definition");
        var atlas = definition.GetProperty("atlas").GetString()!;
        if (definition.TryGetProperty("lookDirections", out var directions))
            LookDirections = directions.EnumerateArray().Select(frame => sheets[atlas][frame.GetInt32()]).ToArray();
        LookForwardAnimation = lookForwardAnimation;
        if (definition.TryGetProperty("lookForward", out var forward))
            LookForwardFrame = forward.ValueKind == JsonValueKind.Number
                ? sheets[atlas][forward.GetInt32()]
                : lookForwardAnimation?[0].Image ?? sheets[forward.GetString()!][0];
        Frame[] Sequence(JsonElement clip)
        {
            var images = sheets[clip.TryGetProperty("atlas", out var sheet) ? sheet.GetString()! : atlas];
            var times = clip.GetProperty("durationsMs");
            return clip.GetProperty("frames").EnumerateArray().Select((f, i) =>
                new Frame(images[f.GetInt32()], times[i].GetInt32())).ToArray();
        }
        clips = definition.GetProperty("clips").EnumerateObject().ToDictionary(c => c.Name, c => {
            var sequences = new List<Frame[]> { Sequence(c.Value) };
            if (c.Value.TryGetProperty("variants", out var variants))
                sequences.AddRange(variants.EnumerateArray().Select(Sequence));
            int? selected = c.Value.TryGetProperty("selection", out var selection) && selection.ValueKind == JsonValueKind.String
                ? null : selection.ValueKind == JsonValueKind.Number ? selection.GetInt32() : 0;
            return new Motion(sequences.ToArray(), selected);
        });
    }

    internal Frame[] Clip(string state)
    {
        var motion = clips[state];
        if (motion.Selection is int fixedIndex) return motion.Sequences[fixedIndex];
        long now = Environment.TickCount64;
        if (!choices.TryGetValue(state, out var choice) || now - choice.Since >= 300_000)
            choices[state] = choice = (now, Random.Shared.Next(motion.Sequences.Length));
        return motion.Sequences[choice.Index];
    }

    internal string Name(string language)
    {
        var source = Item.TryGetProperty("localization", out var localization) ? localization : Item;
        if (source.TryGetProperty("translations", out var names))
            foreach (var tag in new[] {language, language.Split('-')[0]})
                foreach (var translation in names.EnumerateObject())
                    if (translation.Name.Equals(tag, StringComparison.OrdinalIgnoreCase) &&
                        translation.Value.TryGetProperty("name", out var name) && !string.IsNullOrWhiteSpace(name.GetString()))
                        return name.GetString()!;
        return Item.GetProperty("name").GetString()!;
    }

    internal static PetAppearance Bundled(string directory)
    {
        var item = JsonSerializer.Deserialize<JsonElement>(File.ReadAllBytes(Path.Combine(directory, "pet.json")));
        var def = item.GetProperty("definition");
        var grids = new List<JsonElement> { def };
        if (def.TryGetProperty("sheets", out var more)) grids.AddRange(more.EnumerateArray());
        var sheets = new Dictionary<string, BitmapSource[]>();
        foreach (var grid in grids)
        {
            var path = grid.GetProperty("atlas").GetString()!;
            sheets[path] = Decode(File.ReadAllBytes(Path.Combine(directory, path)), def, grid, false);
        }
        Frame[]? forwardAnimation = null;
        if (ForwardPath(def) is { } forward)
        {
            var bytes = File.ReadAllBytes(Path.Combine(directory, forward));
            if (forward.EndsWith(".gif", StringComparison.Ordinal))
                forwardAnimation = DecodeForwardGif(bytes, def, null);
            else
                sheets[forward] = Decode(bytes, def, 1, 1, false);
        }
        return new(item, sheets, forwardAnimation);
    }

    internal static async Task<PetAppearance> Load(string? resources, JsonElement item,
        Func<string, CancellationToken, Task<byte[]>> read, CancellationToken token)
    {
        var def = item.GetProperty("definition");
        var grids = new List<JsonElement> { def };
        if (def.TryGetProperty("sheets", out var more)) grids.AddRange(more.EnumerateArray());
        var files = item.GetProperty("files").EnumerateArray().ToDictionary(f => f.GetProperty("path").GetString()!,
            f => f.GetProperty("sha256").GetString());
        var sheets = new Dictionary<string, BitmapSource[]>();
        async Task<byte[]> ReadVerified(string path)
        {
            var bytes = await read(path, token);
            if (bytes.Length > 20 * 1024 * 1024 || Convert.ToHexStringLower(SHA256.HashData(bytes)) != files[path])
                throw new InvalidDataException("invalid_pet_sheet");
            return bytes;
        }
        foreach (var grid in grids)
        {
            var path = grid.GetProperty("atlas").GetString()!;
            var bytes = await ReadVerified(path);
            var gif = path.EndsWith(".gif", StringComparison.Ordinal);
            if (gif || path.EndsWith(".svg", StringComparison.Ordinal))
                bytes = await Rasterize(resources ?? throw new InvalidDataException("unsupported_dev_pet_sheet"), bytes, token);
            sheets[path] = await Task.Run(() => Decode(bytes, def, grid, gif), token);
        }
        Frame[]? forwardAnimation = null;
        if (ForwardPath(def) is { } forward)
        {
            var bytes = await ReadVerified(forward);
            if (forward.EndsWith(".gif", StringComparison.Ordinal))
            {
                var raster = resources == null ? null : await Rasterize(resources, bytes, token);
                forwardAnimation = await Task.Run(() => DecodeForwardGif(bytes, def, raster), token);
            }
            else
                sheets[forward] = await Task.Run(() => Decode(bytes, def, 1, 1, false), token);
        }
        return new(item, sheets, forwardAnimation);
    }

    private static string? ForwardPath(JsonElement definition) =>
        definition.TryGetProperty("lookForward", out var value) && value.ValueKind == JsonValueKind.String
            ? value.GetString() : null;

    private static Frame[] DecodeForwardGif(byte[] bytes, JsonElement definition, byte[]? raster)
    {
        using var stream = new MemoryStream(bytes);
        var source = new GifBitmapDecoder(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        var images = raster == null ? null : Decode(raster, definition, source.Frames.Count, 1, true);
        return source.Frames.Select((frame, index) =>
        {
            var meta = frame.Metadata as BitmapMetadata;
            var delay = meta?.GetQuery("/grctlext/Delay") is ushort value ? Math.Max(20, value * 10) : 100;
            frame.Freeze();
            return new Frame(images?[index] ?? frame, delay);
        }).ToArray();
    }

    private static async Task<byte[]> Rasterize(string resources, byte[] input, CancellationToken token)
    {
        var start = new ProcessStartInfo(Path.Combine(resources, "bin", "node.exe")) {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true };
        start.Environment.Remove("NODE_OPTIONS");
        start.Environment.Remove("NODE_PATH");
        PrivateStorage.ApplySystemTempEnvironment(start);
        start.ArgumentList.Add(Path.Combine(resources, "pet-sheet.mjs"));
        using var process = Process.Start(start)!;
        using var stop = token.Register(() => { try { process.Kill(); } catch (InvalidOperationException) { } });
        using var output = new MemoryStream();
        var read = process.StandardOutput.BaseStream.CopyToAsync(output, token);
        try { await process.StandardInput.BaseStream.WriteAsync(input, token); }
        finally { process.StandardInput.Close(); }
        await Task.WhenAll(read, process.WaitForExitAsync(token));
        if (process.ExitCode != 0) throw new InvalidDataException("invalid_pet_sheet");
        return output.ToArray();
    }

    private static BitmapSource[] Decode(byte[] bytes, JsonElement def, JsonElement grid, bool vertical) =>
        Decode(bytes, def, grid.GetProperty("columns").GetInt32(), grid.GetProperty("rows").GetInt32(), vertical);

    private static BitmapSource[] Decode(byte[] bytes, JsonElement def, int columns, int rows, bool vertical)
    {
        using var stream = new MemoryStream(bytes);
        var atlas = BitmapFrame.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        atlas.Freeze();
        int count = columns * rows;
        int cols = vertical ? 1 : columns;
        int w = def.GetProperty("frameWidth").GetInt32(), h = def.GetProperty("frameHeight").GetInt32();
        if (atlas.PixelWidth != cols * w || atlas.PixelHeight != count / cols * h) throw new InvalidDataException("invalid_pet_grid");
        return Enumerable.Range(0, count).Select(i => {
            var frame = new CroppedBitmap(atlas, new Int32Rect(i % cols * w, i / cols * h, w, h));
            frame.Freeze();
            return (BitmapSource)frame;
        }).ToArray();
    }
}
