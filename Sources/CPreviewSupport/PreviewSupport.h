#include <fcntl.h>
#include <libxml/HTMLparser.h>

static inline int epub_open_at(int directory, const char *name, int flags) {
    return openat(directory, name, flags);
}

static inline xmlChar *epub_html_attribute(xmlNodePtr element, const char *name) {
    return xmlGetProp(element, (const xmlChar *)name);
}

static inline void epub_free_xml_string(xmlChar *value) {
    xmlFree(value);
}
