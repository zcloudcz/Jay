import 'package:idb_shim/idb_browser.dart';

import 'indexed_upload_store.dart';
import 'media_store.dart';

MediaStore createMediaStore() => IndexedUploadStore(idbFactoryNative);
