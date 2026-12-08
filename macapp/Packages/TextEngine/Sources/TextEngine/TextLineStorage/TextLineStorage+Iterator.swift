//
//  TextLineStorage+Iterator.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 7/16/23.
//

import Foundation

/// # Dev Note
///
/// For these iterators, prefer `.getLine(atIndex: )` for finding the next item in the iteration.
/// Using plain indexes instead of y positions or ranges has led to far fewer edge cases.
extension TextLineStorage {
  /// Iterate over all lines overlapping a range of `y` positions. Positions in the middle of line contents will
  /// return that line.
  /// - Parameters:
  ///   - minY: The minimum y position to start at.
  ///   - maxY: The maximum y position to stop at.
  /// - Returns: A lazy iterator for retrieving lines.
  public func linesStartingAt(_ minY: CGFloat, until maxY: CGFloat) -> TextLineStorageYIterator {
    TextLineStorageYIterator(storage: self, minY: minY, maxY: maxY)
  }

  /// Iterate over all lines overlapping a range in the document.
  /// - Parameter range: The range to query.
  /// - Returns: A lazy iterator for retrieving lines.
  public func linesInRange(_ range: NSRange) -> TextLineStorageRangeIterator {
    TextLineStorageRangeIterator(storage: self, range: range)
  }

  // Each iterator steps from a line's node to the next (`position(after:)`), reading the node's
  // length and height as it steps, so a line's height may change while it is walked. Adding or
  // removing lines may not: collect the lines first, as `TextLineStorage.rebuild` does. The layout
  // manager's own iterators look lines up by index instead, for a layout pass that may.

  public struct TextLineStorageYIterator: LazySequenceProtocol, IteratorProtocol {
    private let storage: TextLineStorage
    private let minY: CGFloat
    private let maxY: CGFloat
    private var current: NodePosition?

    init(storage: TextLineStorage, minY: CGFloat, maxY: CGFloat) {
      self.storage = storage
      self.minY = minY
      self.maxY = maxY
    }

    public mutating func next() -> TextLinePosition? {
      let next: NodePosition?
      if let current {
        next = storage.position(after: current).flatMap { $0.yPos < maxY ? $0 : nil }
      } else {
        next = storage.search(forYPosition: minY)
      }
      guard let next else { return nil }
      current = next
      return TextLinePosition(position: next)
    }
  }

  public struct TextLineStorageRangeIterator: LazySequenceProtocol, IteratorProtocol {
    private let storage: TextLineStorage
    private let range: NSRange
    private var current: NodePosition?

    init(storage: TextLineStorage, range: NSRange) {
      self.storage = storage
      self.range = range
    }

    public mutating func next() -> TextLinePosition? {
      let next: NodePosition?
      if let current {
        guard current.textPos + current.node.length < range.max else { return nil }
        next = storage.position(after: current)
      } else {
        next = storage.search(for: range.location)
      }
      guard let next else { return nil }
      current = next
      return TextLinePosition(position: next)
    }
  }
}

extension TextLineStorage: LazySequenceProtocol {
  public func makeIterator() -> TextLineStorageIterator {
    TextLineStorageIterator(storage: self)
  }

  public struct TextLineStorageIterator: IteratorProtocol {
    private let storage: TextLineStorage
    private var current: NodePosition?

    init(storage: TextLineStorage) {
      self.storage = storage
    }

    public mutating func next() -> TextLinePosition? {
      let next: NodePosition?
      if let current {
        guard current.textPos + current.node.length < storage.length else { return nil }
        next = storage.position(after: current)
      } else {
        next = storage.search(for: 0)
      }
      guard let next else { return nil }
      current = next
      return TextLinePosition(position: next)
    }
  }
}
