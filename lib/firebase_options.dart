import 'dart:io';

import 'package:firebase_core/firebase_core.dart';

/// The app's Firebase project, only used for push notifications (Firebase
/// Cloud Messaging). These are client identifiers, not secrets: every copy of
/// the app contains them. The notifications themselves are end-to-end
/// encrypted; Firebase and the relay only ever see ciphertext.
FirebaseOptions get firebaseOptions => Platform.isIOS ? _ios : _android;

const _android = FirebaseOptions(
  apiKey: 'AIzaSyDtRzBa7ZRAn3NsUaMhhkgqFnTCMuPOpk8',
  appId: '1:459946360782:android:4f4d0f9bae11929ee8359f',
  messagingSenderId: '459946360782',
  projectId: 'webtrees-mobile-6094d',
  storageBucket: 'webtrees-mobile-6094d.firebasestorage.app',
);

const _ios = FirebaseOptions(
  apiKey: 'AIzaSyAkkdalmUfTcfmbkUW9OOFdFPsvwsSsuBg',
  appId: '1:459946360782:ios:91a5b07e0ba23c5fe8359f',
  messagingSenderId: '459946360782',
  projectId: 'webtrees-mobile-6094d',
  storageBucket: 'webtrees-mobile-6094d.firebasestorage.app',
  iosBundleId: 'net.webtrees.webtreesmobile',
);
