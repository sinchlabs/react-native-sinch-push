// React Native UI components for react-test-renderer tests. Extends the shared
// native-module mock (`./react-native.ts`, owned by the JS core) with host
// components rendered as plain elements named after the RN component.
// Use in a test: jest.mock('react-native', () => require('./__mocks__/react-native-ui')).

import React from 'react';

const base = jest.requireActual('./react-native.ts') as Record<string, any>;

type Props = Record<string, any> & { children?: React.ReactNode };

function host(name: string) {
  const Component = (props: Props) => React.createElement(name, props, props.children);
  Component.displayName = name;
  return Component;
}

/** A View whose ref carries a fake react tag, so `findNodeHandle` has something to resolve. */
const View = React.forwardRef<{ __tag: number }, Props>((props, ref) => {
  React.useImperativeHandle(ref, () => ({ __tag: 7 }));
  return React.createElement('View', props, props.children);
});
View.displayName = 'View';

/** Real RN Modal renders nothing while not visible. */
function Modal(props: Props) {
  return props.visible ? React.createElement('Modal', props, props.children) : null;
}

/** Resolves the function forms of `style` and `children` like RN does at rest. */
function Pressable(props: Props) {
  const state = { pressed: false };
  const style = typeof props.style === 'function' ? props.style(state) : props.style;
  const children = typeof props.children === 'function' ? props.children(state) : props.children;
  return React.createElement('Pressable', { ...props, style }, children);
}

function flatten(style: unknown): Record<string, unknown> {
  if (!style) return {};
  if (Array.isArray(style)) return Object.assign({}, ...style.map(flatten));
  return style as Record<string, unknown>;
}

const StatusBar = Object.assign(host('StatusBar'), { currentHeight: 24 as number | undefined });

const dimensions = {
  screen: { width: 412, height: 915, scale: 2.625, fontScale: 1 },
  window: { width: 412, height: 867, scale: 2.625, fontScale: 1 },
};

module.exports = {
  ...base,
  View,
  findNodeHandle: (ref: { __tag?: number } | null) => ref?.__tag ?? null,
  Text: host('Text'),
  Image: host('Image'),
  ScrollView: host('ScrollView'),
  SafeAreaView: host('SafeAreaView'),
  ActivityIndicator: host('ActivityIndicator'),
  StatusBar,
  Modal,
  Pressable,
  StyleSheet: { create: <T,>(s: T) => s, flatten, hairlineWidth: 0.5 },
  Dimensions: { get: (k: 'screen' | 'window') => dimensions[k] },
};
