using System.Runtime.InteropServices;

namespace PinClip.Windows.Core;

internal static class PinClipNative
{
    private const string DllName = "pinclip_ffi";

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate void EventCallbackDelegate(IntPtr eventNameUtf8, IntPtr userData);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    internal static extern IntPtr pinclip_create(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? dataDirUtf8,
        out IntPtr outError);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void pinclip_destroy(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void pinclip_set_event_callback(
        IntPtr handle,
        EventCallbackDelegate? callback,
        IntPtr userData);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void pinclip_start_clipboard_watcher(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void pinclip_stop_clipboard_watcher(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    internal static extern IntPtr pinclip_invoke(
        IntPtr handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string actionUtf8,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? payloadJsonUtf8);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    internal static extern IntPtr pinclip_privacy_scan_bgra(
        IntPtr handle,
        ulong selectionId,
        IntPtr bgra,
        nuint bufferLen,
        uint width,
        uint height,
        [MarshalAs(UnmanagedType.I1)] bool includeText,
        [MarshalAs(UnmanagedType.I1)] bool includeAvatars,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? bundledPacksDir);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    internal static extern IntPtr pinclip_scroll_push_bgra(
        IntPtr handle,
        IntPtr bgra,
        uint width,
        uint height,
        uint stride);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    internal static extern IntPtr pinclip_scroll_push_bgra_v2(
        IntPtr handle,
        ulong sessionId,
        IntPtr bgra,
        nuint bufferLen,
        uint width,
        uint height,
        uint stride,
        [MarshalAs(UnmanagedType.I1)] bool includePreview);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void pinclip_string_free(IntPtr ptr);

    internal static string ReadAndFreeUtf8(IntPtr ptr)
    {
        if (ptr == IntPtr.Zero) return string.Empty;
        try
        {
            return Marshal.PtrToStringUTF8(ptr) ?? string.Empty;
        }
        finally
        {
            pinclip_string_free(ptr);
        }
    }
}
