using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace PinClip.Windows.Controls;

/// <summary>Tracks additions and text edits in the order they occurred.</summary>
internal sealed class AnnotationHistory(UIElementCollection children)
{
    private sealed record Change(UIElement Element, Action Undo, Action Redo);

    private Stack<Change> _undo = new();
    private Stack<Change> _redo = new();

    public bool CanUndo => _undo.Count > 0;
    public bool CanRedo => _redo.Count > 0;
    public IEnumerable<UIElement> RedoElements => _redo.Select(change => change.Element);

    public void RecordAddition(UIElement element)
    {
        Record(new Change(element, () => children.Remove(element), () => children.Add(element)));
    }

    public void EditText(TextBlock element, string text, Brush foreground)
    {
        if (text.Length == 0)
        {
            Remove(element);
            return;
        }

        string before = element.Text;
        Brush beforeColor = element.Foreground;
        if (before == text && Equals(beforeColor, foreground)) return;

        void SetText(string value, Brush color)
        {
            element.Text = value;
            element.Foreground = color;
        }

        SetText(text, foreground);
        Record(new Change(element, () => SetText(before, beforeColor), () => SetText(text, foreground)));
    }

    public void Remove(UIElement element)
    {
        int index = children.IndexOf(element);
        if (index < 0) return;
        children.RemoveAt(index);
        Record(new Change(element,
            () => children.Insert(Math.Min(index, children.Count), element),
            () => children.Remove(element)));
    }

    public void RecordTransform(AnnotationTransform.Snapshot before, Rect target, Rect limit)
    {
        if (target == before.Bounds) return;
        Record(new Change(before.Element,
            () => AnnotationTransform.Restore(before),
            () => AnnotationTransform.ApplyTransform(before, target, limit)));
    }

    public UIElement? Undo()
    {
        if (!_undo.TryPop(out var change)) return null;
        change.Undo();
        _redo.Push(change);
        return change.Element;
    }

    public UIElement? Redo()
    {
        if (!_redo.TryPop(out var change)) return null;
        change.Redo();
        _undo.Push(change);
        return change.Element;
    }

    public void Forget(UIElement element)
    {
        children.Remove(element);
        _undo = new Stack<Change>(_undo.Reverse().Where(change => !ReferenceEquals(change.Element, element)));
        _redo = new Stack<Change>(_redo.Reverse().Where(change => !ReferenceEquals(change.Element, element)));
    }

    public void Clear()
    {
        _undo.Clear();
        _redo.Clear();
    }

    private void Record(Change change)
    {
        _undo.Push(change);
        _redo.Clear();
    }
}
