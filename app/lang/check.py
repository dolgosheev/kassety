#!/usr/bin/env python3
# Проверка переводов: каждая строка интерфейса из Kassety.swift (всё, что стоит в T("…") и Lang.variants("…"))
# должна быть в lang/en.json и lang/zh.json с тем же числом вставок %@. Запуск: python3 lang/check.py
import re, sys, json
CYR = re.compile('[А-Яа-яЁё]')
def scan(src):
    out = []  # (start, end, key, depth)
    n = len(src)
    def string(i, depth):
        # i на открывающей кавычке; возвращает позицию после закрывающей
        j = i + 1; key = []
        while j < n:
            c = src[j]
            if c == '\\':
                if src[j+1] == '(':
                    j = code(j + 2, depth + 1, True); key.append('%@'); continue
                e = src[j+1]
                if e == 'u':
                    m = re.match(r'u\{([0-9A-Fa-f]+)\}', src[j+1:]); key.append(chr(int(m.group(1), 16))); j += 1 + m.end(); continue
                key.append({'n': '\n', 't': '\t', '"': '"', '\\': '\\', "'": "'", '0': '\0', 'r': '\r'}[e]); j += 2; continue
            if c == '"':
                out.append((i, j + 1, ''.join(key), depth)); return j + 1
            key.append(c); j += 1
        raise SystemExit('незакрытая строка с %d' % i)
    def code(i, depth, inner):
        # inner: идём до закрывающей скобки вставки; возвращает позицию после неё
        par = 0; j = i
        while j < n:
            c = src[j]
            if c == '"': j = string(j, depth); continue
            if c == '/' and src[j+1] == '/':
                while j < n and src[j] != '\n': j += 1
                continue
            if c == '/' and src[j+1] == '*':
                j = src.index('*/', j) + 2; continue
            if inner:
                if c == '(': par += 1
                elif c == ')':
                    if par == 0: return j + 1
                    par -= 1
            j += 1
        return j
    code(0, 0, False)
    return out

if __name__ == '__main__':
    import os
    here = os.path.dirname(os.path.abspath(__file__)); src = open(os.path.join(here, '..', 'Kassety.swift')).read()
    keys = []
    for a, b, key, depth in scan(src):
        if (src[a-2:a] == 'T(' or src[a-14:a] == 'Lang.variants(') and key not in keys: keys.append(key)
    bad = 0
    for lang in ('en', 'zh'):
        t = json.load(open(os.path.join(here, lang + '.json')))
        for k in keys:
            if k not in t: print(lang, 'нет перевода:', repr(k)); bad += 1
            elif t[k].count('%@') + len(re.findall(r'%\d\$@', t[k])) != k.count('%@'): print(lang, 'другое число вставок:', repr(k)); bad += 1
        for k in t:
            if k not in keys: print(lang, 'лишний перевод:', repr(k)); bad += 1
    print('строк:', len(keys), '| замечаний:', bad); sys.exit(1 if bad else 0)
