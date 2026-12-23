abstract interface class AppLoginPopup {
  Future<Uri?> authorize(Uri uri);
  void close();
}
