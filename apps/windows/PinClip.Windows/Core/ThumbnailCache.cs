using System.IO;
using System.Windows.Media.Imaging;

namespace PinClip.Windows.Core;

/// <summary>
/// Bounded thread-safe LRU cache for decoded frozen clipboard thumbnails.
/// Decodes off the UI thread with BitmapCacheOption.OnLoad so file handles close immediately
/// and scrolling 200+ items stays 120fps. Cleared on 120s idle panel teardown.
/// </summary>
public sealed class ThumbnailCache
{
    private readonly int _maxEntries;
    private readonly object _lock = new();
    private readonly Dictionary<string, LinkedListNode<(string Key, BitmapSource Image)>> _map = new(StringComparer.OrdinalIgnoreCase);
    private readonly LinkedList<(string Key, BitmapSource Image)> _lru = new();

    public ThumbnailCache(int maxEntries = 120)
    {
        _maxEntries = Math.Max(16, maxEntries);
    }

    public BitmapSource? TryGet(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return null;
        lock (_lock)
        {
            if (_map.TryGetValue(path, out var node))
            {
                _lru.Remove(node);
                _lru.AddFirst(node);
                return node.Value.Image;
            }
        }
        return null;
    }

    public Task<BitmapSource?> LoadAsync(string? path, int decodeHeight = 56)
    {
        if (string.IsNullOrWhiteSpace(path)) return Task.FromResult<BitmapSource?>(null);

        var cached = TryGet(path);
        if (cached is not null) return Task.FromResult<BitmapSource?>(cached);

        return Task.Run<BitmapSource?>(() =>
        {
            if (!File.Exists(path)) return null;
            try
            {
                var bmp = new BitmapImage();
                bmp.BeginInit();
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.DecodePixelHeight = decodeHeight;
                bmp.UriSource = new Uri(path);
                bmp.EndInit();
                bmp.Freeze();

                Put(path, bmp);
                return bmp;
            }
            catch
            {
                return null;
            }
        });
    }

    private void Put(string path, BitmapSource img)
    {
        lock (_lock)
        {
            if (_map.TryGetValue(path, out var existing))
            {
                _lru.Remove(existing);
                _map.Remove(path);
            }

            var node = new LinkedListNode<(string, BitmapSource)>((path, img));
            _lru.AddFirst(node);
            _map[path] = node;

            while (_lru.Count > _maxEntries && _lru.Last is { } oldest)
            {
                _lru.RemoveLast();
                _map.Remove(oldest.Value.Key);
            }
        }
    }

    public void Clear()
    {
        lock (_lock)
        {
            _map.Clear();
            _lru.Clear();
        }
    }
}
