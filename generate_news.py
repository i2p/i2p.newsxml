#!./env/bin/python
# -*- coding: utf-8 -*-
from datetime import datetime
from feedgen.feed import FeedGenerator
import glob
import json
from lxml import etree
import re
import os.path
import sys

I2P_OS = os.getenv("I2P_OS", "")
I2P_BRANCH = os.getenv("I2P_BRANCH", "")
DATA_DIR = os.path.join('data')
RELEASE_DIR = os.path.join(DATA_DIR, I2P_OS, I2P_BRANCH)
ENTRIES_FILE = os.path.join(DATA_DIR, 'entries.html')
PLATFORM_ENTRIES_FILE = os.path.join(DATA_DIR, I2P_OS, I2P_BRANCH, 'entries.html')
TRANSLATED_ENTRIES_FILES = os.path.join(DATA_DIR, 'translations/entries.*.html')
TRANSLATED_PLATFORM_ENTRIES_FILES = os.path.join(DATA_DIR, I2P_OS, I2P_BRANCH, 'translations/entries.*.html')
RELEASES_FILE = os.path.join(RELEASE_DIR, 'releases.json')
CRL_FILES = os.path.join(DATA_DIR, 'crls/*.crl')
BLOCKLIST_FILE = os.path.join(DATA_DIR, 'blocklist.xml')

BUILD_DIR = os.path.join('build', I2P_OS, I2P_BRANCH)
NEWS_FILE = os.path.join(BUILD_DIR, 'news.atom.xml')
TRANSLATED_NEWS_FILE = os.path.join(BUILD_DIR, 'news_%s.atom.xml')

# ATOM requires id, title and updated on the feed and on every entry. feedgen
# raises a bare "ValueError: Required fields not set" when they are missing,
# which names neither the file nor the entry. We validate ourselves so a broken
# feed is reported instead of aborting the whole release, and so the reason is
# obvious. Set STRICT=1 to turn a skipped entry back into a hard failure.
STRICT = os.getenv('STRICT', '').lower() in ('1', 'true', 'yes')

# Used when a feed's <header title=""> is empty, which ATOM will not accept.
DEFAULT_FEED_TITLE = 'I2P News'

# Entries skipped while generating the current feed, so generate_feed can
# report them and count them against the file it is about to write.
skipped = []

def load_entries(fg, entries_file, platform_entries_file=None):
    # Keyed by the entry id, which is unique per article. Keying by the
    # published date instead silently dropped every article that happened to
    # share a timestamp with another one - data/entries.html has two on
    # 2018-01-04T12:00:00Z, so one of them never made it into the feed.
    metadatas = {}
    order = []

    print('Loading entries from %s' % entries_file)
    entries = prepare_entries_file(fg, entries_file)
    collect_entries(metadatas, order, entries, entries_file)

    if platform_entries_file and platform_entries_file != entries_file \
            and os.path.exists(platform_entries_file) \
            and platform_entries_file != ENTRIES_FILE:
        print('Loading platform entries from %s' % platform_entries_file)
        entries = prepare_entries_file(fg, platform_entries_file, set_feed_title=False)
        # A platform article that reuses an id already loaded replaces it, so a
        # platform specific version of a shared release announcement wins.
        collect_entries(metadatas, order, entries, platform_entries_file)

    # Sort oldest first; fg.add_entry() prepends, so the feed ends up newest
    # first. The id is the tie breaker, keeping the order deterministic.
    ordered = sorted(order, key=lambda entry_id: (metadatas[entry_id]['published'], entry_id))

    for entry_id in ordered:
        metadata = metadatas[entry_id]
        fe = fg.add_entry()
        fe.id(metadata['id'])
        fe.title(metadata['title'])
        # Keep emitting <summary/> when the article has the tag, matching the
        # previous output; only skip it when the tag was absent altogether.
        if 'summary' in metadata:
            fe.summary(metadata['summary'])
        if metadata.get('href'):
            fe.link(href=metadata['href'])
        if metadata.get('author'):
            fe.author(name=metadata['author'])
        if metadata.get('published'):
            fe.published(metadata['published'])
        fe.updated(metadata['updated'])
        fe.content(metadata['content'], type='xhtml')

    return len(ordered)


def collect_entries(metadatas, order, entries, entries_file):
    '''Parse the <article> blocks from one entries file into metadatas.

    Entries which ATOM requires to have an id, a title and an updated date are
    skipped with a warning naming the file and the entry, rather than raising
    out of feedgen with an unhelpful "Required fields not set".
    '''
    # split() creates a junk final element with trailing </div>
    for entry_str in entries[:-1]:
        entry_parts = entry_str.split('</details>', 1)
        md = extract_entry_metadata(entry_parts[0])
        md['content'] = entry_parts[1] if len(entry_parts) > 1 else ''
        invalid = invalid_entry_reason(md)
        if invalid:
            message = 'skipping entry %s (%s)' % (md.get('id') or '<no id>', invalid)
            skipped.append('%s: %s' % (entries_file, message))
            if STRICT:
                raise ValueError(message)
            continue
        if md['id'] not in metadatas:
            order.append(md['id'])
        metadatas[md['id']] = md


def invalid_entry_reason(md):
    '''Return why an entry cannot be published, or None when it is usable.'''
    missing = [field for field in ('id', 'title', 'updated') if not md.get(field)]
    if missing:
        return 'missing required field(s): %s' % ', '.join(missing)
    # A translation pulled from Weblate before it is started keeps the
    # "urn:uuid:" skeleton, which is not an identity at all.
    if md['id'].rstrip(' :') == 'urn:uuid':
        return 'placeholder id %r with no UUID' % md['id']
    if not re.match(r'^(urn:[a-z0-9][a-z0-9-]{0,31}:|[a-z][a-z0-9+.-]*://)', md['id'], re.I):
        return 'id %r is not a URI' % md['id']
    if not md.get('href') and not md.get('content'):
        return 'neither an href nor a body'
    return None


def load_feed_metadata(fg):
    fg.id('urn:uuid:60a76c80-d399-11d9-b91C-543213999af6')
    fg.link( href='http://i2p-projekt.i2p/' )
    fg.link( href='http://tc73n4kivdroccekirco7rhgxdg5f3cjvbaapabupeyzrqwv5guq.b32.i2p/news.atom.xml', rel='self' )
    fg.link( href='http://dn3tvalnjz432qkqsvpfdqrwpqkw3ye4n4i2uyfr4jexvo3sp5ka.b32.i2p/news/news.atom.xml', rel='alternate' )

def prepare_entries_file(fg, entries_file=None, set_feed_title=True):
    '''Read one entries.html and return its <article> blocks.

    The feed title and subtitle come from the <header>; a platform file is
    only read for its articles, so it must not overwrite what the main file
    already set (translated platform files have an empty <header title="">).
    '''
    with open(entries_file, encoding='utf-8') as f:
        entries_data = f.read().strip('\n')
        # Replace HTML non-breaking space with unicode
        entries_data = entries_data.replace('&nbsp;', '\u00a0')
        # Strip the leading <div> from translations
        if entries_data.startswith('<div>'):
            entries_data = entries_data[5:]

        entries_parts = entries_data.split('</header>')
        if len(entries_parts) < 2:
            raise ValueError('%s has no </header>, cannot read the feed title' % entries_file)

        if set_feed_title:
            header = entries_parts[0]
            title = re.search(r'title="(.*?)"', header)
            # A translation pulled from Weblate with nothing translated yet has
            # <header title="">, and ATOM will not accept an empty feed title.
            fg.title(title.group(1) if title and title.group(1) else DEFAULT_FEED_TITLE)
            subtitle = header.split('>', 1)[1].strip() if '>' in header else ''
            fg.subtitle(subtitle or None)

        entries = entries_parts[1].split('</article>')
        return entries


def extract_entry_metadata(s):
    m = {k:v.strip('"') for k,v in re.findall(r'(\S+)=(".*?"|\S+)', s)}
    summary = re.findall(r'<summary>(.*)</summary>', s, re.DOTALL)
    if len(summary) > 0:
        m['summary'] = summary[0]
    return m

def load_releases(fg):
    with open(RELEASES_FILE) as json_data:
        d = json.load(json_data)
        for release in d:
            r = fg.i2p.add_release()
            r.date(release['date'])
            r.version(release['version'])
            if 'minVersion' in release:
                r.min_version(release['minVersion'])
            if 'minJavaVersion' in release:
                r.min_java_version(release['minJavaVersion'])

            for update_type, update in release['updates'].items():
                u = r.add_update(update_type)
                if 'clearnet' in update:
                    for url in update['clearnet']:
                        u.clearnet(url)
                if 'clearnetssl' in update:
                    for url in update['clearnetssl']:
                        u.clearnetssl(url)
                if 'torrent' in update:
                    u.torrent(update['torrent'])
                if 'url' in update:
                    for url in update['url']:
                        u.url(url)

def load_revocations(fg):
    # Only add a revocations element if there are CRLs
    r = None
    for crl in glob.glob(CRL_FILES):
        if r is None:
            r = fg.i2p.add_revocations()
        crl_id = os.path.splitext(os.path.basename(crl))[0]
        c = r.add_crl(crl_id)
        c.updated(datetime.fromtimestamp(os.path.getmtime(crl)))
        with open(crl) as f:
            crl_content = f.read().decode('utf8').strip()
            c.content('\n%s\n' % crl_content)


def load_blocklist(fg):
    # Only add a blocklist element if there is content
    b = None
    if os.path.isfile(BLOCKLIST_FILE):
        with open(BLOCKLIST_FILE) as f:
            content = '<xml xmlns:i2p="http://geti2p.net/en/docs/spec/updates">%s</xml>' % f.read()
            root = etree.fromstring(content)
            b = fg.i2p.add_blocklist()
            b.from_xml(root.getchildren()[0])


def generate_feed(entries_file=None, platform_entries_file=None):
    language = entries_file and entries_file.split('.')[1] or 'en'
    source = entries_file and entries_file or ENTRIES_FILE
    output = entries_file and TRANSLATED_NEWS_FILE % language or NEWS_FILE

    del skipped[:]
    fg = FeedGenerator()
    fg.load_extension('i2p')
    fg.language(language)
    load_feed_metadata(fg)
    count = load_entries(fg, source, platform_entries_file and platform_entries_file or PLATFORM_ENTRIES_FILE)
    load_releases(fg)
    load_revocations(fg)
    load_blocklist(fg)

    for message in skipped:
        sys.stderr.write('WARNING: %s\n' % message)
    if skipped:
        sys.stderr.write('WARNING: %s produced %s entries, %s were skipped as untranslatable\n' % (
            source, count, len(skipped)))

    if count == 0:
        # Never publish an empty feed, and never leave a stale one from the
        # previous run in build/ to be signed and shipped.
        raise ValueError('has no entries that can be published')

    if not os.path.exists(BUILD_DIR):
        os.makedirs(BUILD_DIR)
    fg.atom_file(output, pretty=True)


if __name__ == '__main__':
    feeds = [None] + glob.glob(TRANSLATED_ENTRIES_FILES)
    failures = []
    for entries_file in feeds:
        source = entries_file and entries_file or ENTRIES_FILE
        try:
            generate_feed(entries_file)
        except Exception as error:
            # One broken feed must not stop the remaining languages from being
            # generated, but it must be visible and it must fail the build.
            failures.append(source)
            sys.stderr.write('ERROR: %s: %s\n' % (source, error))
    if failures:
        sys.stderr.write('%s of %s feeds failed:\n  %s\n' % (
            len(failures), len(feeds), '\n  '.join(failures)))
        sys.exit(1)
