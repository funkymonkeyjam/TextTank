# Third-party materials

TextTank project code is GPL-3.0-or-later. LICENSE retains the upstream Notepad++ notice and GPL text. Notepad++ reference metadata and research are attributed in docs/research; TextTank is an independent project.

- Scintilla 5.6.9: copyright Neil Hodgson and contributors; permissive license in Resources/scintilla-License.txt. Dependencies.lock.json lists the local streamed-loader and Cocoa bidirectional-layout patches and the file hashes produced by each.
- Lexilla 5.5.5: copyright Neil Hodgson and contributors; permissive license in Resources/lexilla-License.txt.
- Boost.Regex 1.90.0 headers from the frozen official Notepad++ source: Boost Software License 1.0, retained in Resources/boost-License.txt and Sources/Search/Boost/LICENSE_1_0.txt; per-file hashes in Sources/Search/Boost/PROVENANCE.json.
- Notepad++ LexUser port and UDL constants: original GPL-2.0-or-later notice retained, distributed in the combined GPL-3.0-or-later application. Port changes and source hashes are in Sources/Languages/LexUserPort/PROVENANCE.json. The pinned upstream engines are unchanged.
- Notepad++ language keyword/style data: imported from pinned GPL-licensed source, per-input hashes in Resources/LanguageProfiles.json. Only data and audited lexer code are reused; no PadPlus or proprietary reference application implementation is included.
- Apple system zlib: used through the platform SDK for bounded raw-deflate SAML decoding; no zlib binary is redistributed.
- Carbon Caret wordmark uses outlined Space Grotesk; font notices are retained under Resources/Brand.

Dependency archive URLs/versions/SHA-256 values and the in-tree Boost/LexUser provenance registry are in Dependencies.lock.json; their per-file source/port hashes remain in the cited PROVENANCE.json files. The local review package includes exact dependency source archives and a corresponding project source archive. No Apple frameworks are redistributed outside the platform-provided runtime.

## Tree-sitter and its JSON grammar

EditorBridge includes the native Tree-sitter 0.27.2 parser and tree-sitter-json 0.24.8. Their MIT notices are in Resources/tree-sitter-License.txt and Resources/tree-sitter-json-License.txt. The Unicode headers used by the parser carry the upstream notices in Resources/tree-sitter-unicode-License.txt. The review package includes the exact source archives and these notices. Dependencies.lock.json records both source commits and archive checksums.

The following MIT permission applies to both projects.

Tree-sitter core, Copyright (c) 2018 Max Brunsfeld
tree-sitter-json, Copyright (c) 2014 Max Brunsfeld

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## LibYAML 0.2.7

TextTank uses the local parser and its event data for YAML selections. The release archive and source commit are pinned in Dependencies.lock.json.

Copyright (c) 2017-2020 Ingy döt Net
Copyright (c) 2006-2016 Kirill Simonov

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies
of the Software, and to permit persons to whom the Software is furnished to do
so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
