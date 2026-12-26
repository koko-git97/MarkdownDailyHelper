from datetime import date
from hashlib import sha256
from pathlib import Path
import json
import os
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / '40_scripts/py_scripts'))
from mdh_db.search_links import extract_links, resolve_link
from mdh_db.search import search, build_search_spans, insert_search_spans
from mdh_db.storage import create_database, open_database, transaction
from mdh_db.quicknotes_search import search_quicknotes
from mdh_db.parser import parse_daily
from mdh_db.aggregate import Concept
import test_search


class ExtractionTests(unittest.TestCase):
    def test_rv01_prefix_decoration_escapes_entities_and_code(self):
        base='https://example.invalid/a'
        cases=[
            (base+' '+base+'bc',[base,base+'bc'],[base,base+'bc']),
            ('**'+base+'** '+base+r'\*\*',[base,base+'**'],[base,base+r'\*\*']),
            (base+' '+base+r'\*b',[base,base+'*b'],[base,base+r'\*b']),
            (base+r'\_b',[base+'_b'],[base+r'\_b']),
            (base+'?x=1&amp;y=2',[base+'?x=1&y=2'],[base+'?x=1&amp;y=2']),
            ('`'+base+'bc` '+base,[base],[base]),
            ('[label]('+base+'bc) '+base,[base+'bc',base],['[label]('+base+'bc)',base]),
            ('![alt]('+base+'bc) '+base,[base+'bc',base],['![alt]('+base+'bc)',base]),
            ('*'+base+'* and '+base+'bc',[base,base+'bc'],[base,base+'bc']),
            ('``'+base+'`` '+base+r'\(b\)',[base+'(b)'],[base+r'\(b\)']),
        ]
        for text,targets,slices in cases:
            with self.subTest(text=text):
                resources=extract_links(text)
                self.assertEqual([r.target for r in resources],targets)
                self.assertEqual([text[r.start:r.stop] for r in resources],slices)

    def test_rv02_plain_labels_and_empty_labels(self):
        text='[**設計** `v1`](https://example.invalid/x) ![**図** `A`](pic.png) [](https://example.invalid/empty) ![](assets/file.png)'
        resources=extract_links(text)
        self.assertEqual([r.label for r in resources],['設計 v1','図 A','',''])
        self.assertEqual([r.target for r in resources],['https://example.invalid/x','pic.png','https://example.invalid/empty','assets/file.png'])

    def test_supported_syntax_and_exclusions(self):
        body = '\n\n'.join([
            '![local](img/a.png) ![web](https://example.invalid/image.webp)',
            '[label](https://example.invalid/a_(b)?x=1&y=2 "title")',
            '<https://example.invalid/auto> bare https://example.invalid/bare.',
            '(https://example.invalid/a_(b)). https://example.invalid/x?arg=yes&x=2!',
            '[![nested](pic.gif)](https://example.invalid/view)',
            '| item |\n| --- |\n| ![table](table.bmp) |',
            '> [quote](https://example.invalid/quote)\n\n- ![list](list.tif)',
            '```md\n![code](no.png) https://example.invalid/code\n```',
            '    ![code](no.png) https://example.invalid/code',
            '`https://example.invalid/code`',
            '[ref][id] ![refimg][img]\n\n[id]: https://example.invalid/ref\n[img]: ref.png',
            '<div>\n![html](no.png) https://example.invalid/html\n</div>',
            '<code>https://example.invalid/html</code>',
        ])
        items = extract_links(body)
        targets = [r.target for r in items]
        self.assertEqual(len(items), 12, targets)
        self.assertEqual(sum(r.resource_kind == 'image' for r in items), 5)
        self.assertEqual(sum(r.resource_kind == 'url' for r in items), 7)
        self.assertFalse(any('code' in t or '/ref' in t or 'html' in t for t in targets))
        self.assertIn('https://example.invalid/a_(b)?x=1&y=2', targets)
        self.assertIn('https://example.invalid/x?arg=yes&x=2', targets)
        self.assertEqual(len(set((r.start,r.stop,r.resource_kind) for r in items)),len(items))
        for item in items:
            self.assertTrue(body[item.start:item.stop])
            self.assertEqual(item.line,body.count('\n',0,item.start)+1)

    def test_repeated_records_are_not_deduplicated_across_sections_or_cells(self):
        text='### One\n\n[x](https://example.invalid/same)\n\n### Two\n\n[x](https://example.invalid/same)\n\n| A | B |\n| --- | --- |\n| ![x](same.png) | ![x](same.png) |'
        items=extract_links(text)
        self.assertEqual(len(items),4)
        self.assertEqual([item.section_title for item in items[:2]],['One','Two'])
        self.assertEqual(len({item.start for item in items}),4)
        for item in items:
            self.assertIn(item.target,text[item.start:item.stop])

    def test_positions_sections_unicode_and_newlines(self):
        for eol in ('\n','\r\n','\r'):
            body=eol.join(['## Topic','', '### 詳細', '', '🙂 ![画像](pic.png)', '', '## Next', '', 'https://example.invalid/next'])
            items=extract_links(body,start=13,line=5)
            self.assertEqual(items[0].section_title,'詳細')
            self.assertEqual(items[0].line,9)
            self.assertEqual(items[0].column,3)
            self.assertEqual(body[items[0].start-13:items[0].stop-13],'![画像](pic.png)')
            self.assertIsNone(items[-1].section_title)

    def test_bare_urls_keep_markdown_delimiters_and_alt_text_out(self):
        text='**https://example.invalid/bold** and `https://example.invalid/bold`\n\n![<https://example.invalid/alt>](pic.png)'
        items=extract_links(text)
        self.assertEqual([(i.resource_kind,i.target) for i in items],[('url','https://example.invalid/bold'),('image','pic.png')])

    def test_reference_only_and_risky_schemes(self):
        self.assertEqual(extract_links('[r][id]\n\n[id]: https://example.invalid/ref'),())
        self.assertEqual(extract_links('[bad](javascript:alert(1)) [mail](mailto:a@example)'),())
        self.assertEqual(extract_links('https://example.invalid/a) https://example.invalid/a_(b)')[0].target,'https://example.invalid/a')


class SearchLinkTests(unittest.TestCase):
    seed=test_search.SearchTests.seed
    def setUp(self):
        self.temp=TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.path=Path(self.temp.name)/'index.sqlite'
        create_database(self.path,root_identity='artificial')
    def test_cross_section_conditions_stale_and_read_only(self):
        raw='# ✅ やったこと\n\n## [review] Alpha needle\n\n本文\n\n### 別Section\n\n![a](a.png)\n\nhttps://example.invalid/one\n\n## [mtg] Beta\n\n![other](other.png)\n'
        self.seed(date(2026,11,22),raw.encode())
        before=self.path.read_bytes()
        hits=search(self.path,'needle',resource_kinds=('image','url')).hits
        self.assertEqual(len(hits),1)
        self.assertEqual([r.target for r in hits[0].links],['a.png','https://example.invalid/one'])
        self.assertTrue(all(r.section_title=='別Section' for r in hits[0].links))
        self.assertEqual(len(search(self.path,'',resource_kinds=('image',)).hits),2)
        self.assertEqual(len(search(self.path,'',resource_kinds=('url',),type_filter='REVIEW',concept=Concept('Alpha')).hits),1)
        self.assertFalse(search(self.path,'',resource_kinds=('image',),after=date(2026,11,23)).hits)
        self.assertEqual(self.path.read_bytes(),before)
        self.seed(date(2026,11,23),raw.encode(),state='STALE')
        self.assertEqual(len(search(self.path,'needle',resource_kinds=('image',)).hits),1)
        self.assertEqual(len(search(self.path,'needle',resource_kinds=('image',),include_stale=True).hits),2)
        with self.assertRaises(ValueError): search(self.path,'needle',resource_kinds=('image',),related_concepts=())
    def test_quicknotes_empty_query_and_source_preservation(self):
        root=Path(self.temp.name)/'notes';root.mkdir()
        path=root/'note.md'; raw=b'needle\n\n## Other\n\n![x](pic.png)\n'
        path.write_bytes(raw)
        ordinary=search_quicknotes(root,'needle')
        self.assertNotIn('links',ordinary['hits'][0])
        hit=search_quicknotes(root,'',resource_kinds=('image',))['hits'][0]
        self.assertEqual(hit['links'][0]['target'],'pic.png')
        self.assertEqual(path.read_bytes(),raw)
    def test_disconnected_span_is_not_reinterpreted_as_markdown(self):
        raw='# ✅ やったこと\n\n## needle\n\n![ok](ok.png)\n\n```\n![hidden](hidden.png)\n```\n'.replace('\\n','\n').encode()
        self.seed(date(2026,11,22),raw)
        from mdh_db.search import _with_links
        with open_database(self.path,read_only=False) as db,transaction(db,write=True):
            row=db.execute("SELECT daily_id,kind,group_start,title,start,stop,line,column_no,body FROM search_document WHERE kind='topic'").fetchone()
            a=row[-1].index('![hidden]')
            b=a+len('![hidden](hidden.png)')
            db.execute("UPDATE search_document SET stop=?,body=? WHERE daily_id=? AND kind='topic'",(row[4]+a,row[-1][:a],row[0]))
            db.execute('INSERT INTO search_document VALUES (?,?,?,?,?,?,?,?,?)',(*row[:4],row[4]+a,row[4]+b,row[6]+row[-1][:a].count('\n'),1,row[-1][a:b]))
            from mdh_db.search import SearchHit
            hits,omitted=_with_links(db,(SearchHit('2026-11-22','2026/2026-11/2026-11-22.md','topic',row[2],row[3],'CURRENT','a'*64,()),),('image',))
            self.assertEqual([r.target for r in hits[0].links],['ok.png'])
            self.assertEqual(hits[0].omitted_link_spans,1)
            self.assertEqual(omitted,1)

    def test_normal_raw_has_no_resource_fields(self):
        from mdh_db import __main__ as cli
        from unittest.mock import patch
        self.seed(date(2026,11,22),b'# \xe2\x9c\x85 \xe3\x82\x84\xe3\x81\xa3\xe3\x81\x9f\xe3\x81\x93\xe3\x81\xa8\n\n## needle\n\n![x](pic.png)\n')
        with patch('mdh_db.generation.search_active',side_effect=lambda *a,**kw:search(self.path,a[1],**{k:v for k,v in kw.items() if k not in ('root',)})):
            args=cli._arguments(['search','--store='+str(self.path.parent),'--query=needle'])
            code,result,_=cli._execute(args)
        self.assertEqual(code,0)
        self.assertNotIn('links',result['hits'][0]); self.assertNotIn('omitted_link_spans',result['hits'][0])


class LinkAccessTests(unittest.TestCase):
    def setUp(self):
        self.temp=TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name)/'root';self.root.mkdir()
        self.source=self.root/'source.md'
    def prepare(self,text):
        raw=text.encode();self.source.write_bytes(raw)
        return sha256(raw).hexdigest(),extract_links(text)[0]
    def resolve(self,hash_,item):
        return resolve_link(self.root,'source.md',hash_,item.start,item.stop,item.resource_kind,item.target)
    def test_explicit_resolution_hash_positions_and_disappearance(self):
        hash_,item=self.prepare('![x](picture.png)')
        (self.root/'picture.png').write_bytes(b'fake image')
        self.assertEqual(self.resolve(hash_,item),str(self.root/'picture.png'))
        with self.assertRaises(ValueError): resolve_link(self.root,'source.md',hash_,item.start,item.stop,'image','other.png')
        self.source.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError,'changed'):self.resolve(hash_,item)
        hash_,item=self.prepare('![x](picture.png)');(self.root/'picture.png').unlink()
        with self.assertRaises(OSError):self.resolve(hash_,item)
    def test_image_path_and_extensions_are_restricted(self):
        for target in ('../outside.png','file:///C:/image.png','//server/share/a.png','a.exe','a.png:evil','%2e%2e/outside.png'):
            text='![x]('+target+')'
            if not extract_links(text):
                self.assertTrue(target.startswith(('file:', 'a.png:')))
                continue
            hash_,item=self.prepare(text)
            with self.subTest(target=target),self.assertRaises((ValueError,OSError)):self.resolve(hash_,item)
    def test_http_resolution_does_not_launch_or_fetch(self):
        hash_,item=self.prepare('[x](https://example.invalid/a?x=1&y=2)')
        self.assertEqual(self.resolve(hash_,item),'https://example.invalid/a?x=1&y=2')
    @unittest.skipUnless(os.name=='nt','Windows junction')
    def test_junction_image_is_refused(self):
        outside=self.root.parent/'outside';outside.mkdir();(outside/'x.png').write_bytes(b'fake')
        alias=self.root/'alias'
        subprocess.run(['cmd','/c','mklink','/J',str(alias),str(outside)],capture_output=True,check=True)
        self.addCleanup(alias.rmdir)
        hash_,item=self.prepare('![x](alias/x.png)')
        with self.assertRaisesRegex(ValueError,'link'):self.resolve(hash_,item)
