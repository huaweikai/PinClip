using System.Windows;
using System.Windows.Media;

namespace PinClip.Windows.Platform;

/// <summary>
/// Small visual-tree helpers. Needed because names inside a <c>DataTemplate</c>
/// live in their own namescope and are therefore invisible to
/// <c>FrameworkElement.FindName</c> on the container.
/// </summary>
public static class PinVisualTree
{
    public static T? FindDescendant<T>(DependencyObject? root) where T : DependencyObject
    {
        if (root is null) return null;

        int count = VisualTreeHelper.GetChildrenCount(root);
        for (int i = 0; i < count; i++)
        {
            DependencyObject child = VisualTreeHelper.GetChild(root, i);
            if (child is T match) return match;
            T? nested = FindDescendant<T>(child);
            if (nested is not null) return nested;
        }

        return null;
    }

    public static FrameworkElement? FindByName(DependencyObject? root, string name)
    {
        if (root is null) return null;

        if (root is FrameworkElement fe && fe.Name == name) return fe;

        int count = VisualTreeHelper.GetChildrenCount(root);
        for (int i = 0; i < count; i++)
        {
            FrameworkElement? nested = FindByName(VisualTreeHelper.GetChild(root, i), name);
            if (nested is not null) return nested;
        }

        return null;
    }
}
