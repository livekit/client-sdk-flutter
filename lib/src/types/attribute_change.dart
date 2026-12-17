// Copyright 2026 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'package:meta/meta.dart';

/// One attribute that differs between two updates of a participant.
@internal
@immutable
sealed class AttributeChange {
  const AttributeChange();
}

/// The key was not set before.
@internal
final class AttributeAdded extends AttributeChange {
  const AttributeAdded(this.value);

  final String value;

  @override
  bool operator ==(Object other) => other is AttributeAdded && other.value == value;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => 'AttributeAdded($value)';
}

/// The key was set before and now has a different value.
@internal
final class AttributeUpdated extends AttributeChange {
  const AttributeUpdated({required this.oldValue, required this.newValue});

  final String oldValue;
  final String newValue;

  @override
  bool operator ==(Object other) =>
      other is AttributeUpdated && other.oldValue == oldValue && other.newValue == newValue;

  @override
  int get hashCode => Object.hash(oldValue, newValue);

  @override
  String toString() => 'AttributeUpdated($oldValue -> $newValue)';
}

/// The key was removed.
@internal
final class AttributeRemoved extends AttributeChange {
  const AttributeRemoved(this.oldValue);

  final String oldValue;

  @override
  bool operator ==(Object other) => other is AttributeRemoved && other.oldValue == oldValue;

  @override
  int get hashCode => oldValue.hashCode;

  @override
  String toString() => 'AttributeRemoved($oldValue)';
}

/// Returns the attributes that differ between [oldValues] and [newValues].
@internal
Map<String, AttributeChange> diffAttributes(Map<String, String> oldValues, Map<String, String> newValues) => {
  for (final key in {...oldValues.keys, ...newValues.keys}) key: ?_change(oldValues[key], newValues[key]),
};

AttributeChange? _change(String? oldValue, String? newValue) => switch ((oldValue, newValue)) {
  (null, final value?) => AttributeAdded(value),
  (final value?, null) => AttributeRemoved(value),
  (final o?, final n?) when o != n => AttributeUpdated(oldValue: o, newValue: n),
  _ => null,
};

@internal
extension AttributeChangesValues on Map<String, AttributeChange> {
  /// The changes in the shape the JS and Rust SDKs report: each changed key
  /// with its new value, and a removed key as an empty string.
  Map<String, String> toAttributeValues() => map(
    (key, change) => MapEntry(key, switch (change) {
      AttributeAdded(:final value) => value,
      AttributeUpdated(:final newValue) => newValue,
      AttributeRemoved() => '',
    }),
  );
}
