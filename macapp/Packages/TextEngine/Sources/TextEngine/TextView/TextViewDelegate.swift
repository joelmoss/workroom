//
//  TextViewDelegate.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 9/3/23.
//

import Foundation

public protocol TextViewDelegate: AnyObject {
  func textView(_ textView: TextView, willReplaceContentsIn range: NSRange, with string: String)
  func textView(_ textView: TextView, didReplaceContentsIn range: NSRange, with string: String)
  func textView(_ textView: TextView, shouldReplaceContentsIn range: NSRange, with string: String)
    -> Bool
}

extension TextViewDelegate {
  public func textView(
    _ textView: TextView, willReplaceContentsIn range: NSRange, with string: String
  ) {}
  public func textView(
    _ textView: TextView, didReplaceContentsIn range: NSRange, with string: String
  ) {}
  public func textView(
    _ textView: TextView, shouldReplaceContentsIn range: NSRange, with string: String
  ) -> Bool { true }
}
