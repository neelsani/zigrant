// Settings persistence for the web build: the same text the native build
// writes to ~/.zigrant_settings, kept in localStorage.
addToLibrary({
  zigrant_settings_load__deps: ['$stringToUTF8', '$lengthBytesUTF8'],
  zigrant_settings_load: function (buf, cap) {
    var s = '';
    try { s = localStorage.getItem('zigrant_settings') || ''; } catch (e) {}
    if (lengthBytesUTF8(s) + 1 > cap) return 0;
    return stringToUTF8(s, buf, cap);
  },
  zigrant_settings_save__deps: ['$UTF8ToString'],
  zigrant_settings_save: function (ptr, len) {
    try { localStorage.setItem('zigrant_settings', UTF8ToString(ptr, len)); } catch (e) {}
  },
});
