package com.fongmi.android.tv.utils;

import com.fongmi.android.tv.App;
import com.fongmi.android.tv.bean.Site;
import com.github.catvod.utils.Prefers;
import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.reflect.TypeToken;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

public class ScriptManager {

    private static final String KEY = "script_folders";
    private static final String KEY_FILES = "script_files";

    private static class Loader {
        static final ScriptManager INSTANCE = new ScriptManager();
    }

    private ScriptManager() {
    }

    public static ScriptManager get() {
        return Loader.INSTANCE;
    }

    public List<String> getFolders() {
        try {
            List<String> folders = App.gson().fromJson(Prefers.getString(KEY), new TypeToken<List<String>>() {
            }.getType());
            return folders == null ? new ArrayList<>() : folders;
        } catch (Exception e) {
            return new ArrayList<>();
        }
    }

    public boolean addFolder(String path) {
        List<String> folders = getFolders();
        if (folders.contains(path)) return false;
        folders.add(path);
        save(folders);
        return true;
    }

    public void removeFolder(String path) {
        List<String> folders = getFolders();
        if (folders.remove(path)) save(folders);
    }

    private void save(List<String> folders) {
        // 0.1.143：文件夹登记变了，扫描缓存作废，下次扫重新算。
        cachedFingerprint = null;
        cachedSites = null;
        Prefers.put(KEY, App.gson().toJson(folders));
    }

    /** 单独导入的 .py/.js 文件（不在文件夹里的单个源）。 */
    public List<String> getFiles() {
        try {
            List<String> files = App.gson().fromJson(Prefers.getString(KEY_FILES), new TypeToken<List<String>>() {
            }.getType());
            return files == null ? new ArrayList<>() : files;
        } catch (Exception e) {
            return new ArrayList<>();
        }
    }

    public boolean addFile(String path) {
        List<String> files = getFiles();
        if (files.contains(path)) return false;
        files.add(path);
        saveFiles(files);
        return true;
    }

    public void removeFile(String path) {
        List<String> files = getFiles();
        if (files.remove(path)) saveFiles(files);
    }

    private void saveFiles(List<String> files) {
        // 0.1.143：单独文件登记变了，扫描缓存作废，下次扫重新算。
        cachedFingerprint = null;
        cachedSites = null;
        Prefers.put(KEY_FILES, App.gson().toJson(files));
    }

    public List<File> scanFiles() {
        List<File> files = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        for (String folder : getFolders()) collectFiles(new File(folder), files, seen, 0);
        for (String path : getFiles()) {
            File file = new File(path);
            if (!file.isFile()) continue;
            String lower = file.getName().toLowerCase();
            if ((lower.endsWith(".py") || lower.endsWith(".js")) && seen.add(file.getAbsolutePath())) files.add(file);
        }
        files.sort((a, b) -> a.getName().compareToIgnoreCase(b.getName()));
        return files;
    }

    /** 递归扫子文件夹（最多 2 层：js/、py/、api/ 这种布局）；跳过 . 开头的隐藏目录。 */
    private void collectFiles(File dir, List<File> files, Set<String> seen, int depth) {
        File[] children = dir.isDirectory() ? dir.listFiles() : null;
        if (children == null) return;
        for (File file : children) {
            if (file.isDirectory()) {
                if (depth < 2 && !file.getName().startsWith(".")) collectFiles(file, files, seen, depth + 1);
            } else if (file.isFile()) {
                String lower = file.getName().toLowerCase();
                if ((lower.endsWith(".py") || lower.endsWith(".js")) && seen.add(file.getAbsolutePath())) files.add(file);
            }
        }
    }

    /** 0.1.145：当前扫描指纹（文件夹清单 + 文件路径/修改时间/大小）。给 VodConfig 的
     * 建站缓存当 key 用：文件增删改 → 指纹变 → 缓存失效。现算一次（只列目录、不建 Site）。 */
    public String scanFingerprint() {
        return fingerprint(scanFiles());
    }

    // 0.1.143：文件夹扫描结果缓存。每次切接口/加载配置都重扫文件夹（130 个文件逐个建 Site），
    // 文件没变时直接返回上次的结果，不再重复建 Site。指纹 = 文件夹清单 + 单独文件清单 +
    // 每个文件（路径 + 修改时间 + 大小），文件增删改都会让指纹变掉、重新扫。
    private volatile List<Site> cachedSites;
    private volatile String cachedFingerprint;

    public synchronized List<Site> scan() {
        List<File> files = scanFiles();
        String fingerprint = fingerprint(files);
        if (fingerprint != null && fingerprint.equals(cachedFingerprint) && cachedSites != null) {
            return new ArrayList<>(cachedSites);
        }
        // 0.1.147：内存没命中时先读盘。指纹对得上就用盘里的站列表，不重建 Site。
        if (fingerprint != null) {
            List<Site> disk = readDiskCache(fingerprint);
            if (disk != null) {
                cachedFingerprint = fingerprint;
                cachedSites = new ArrayList<>(disk);
                return new ArrayList<>(disk);
            }
        }
        List<Site> sites = buildSites(files);
        cachedFingerprint = fingerprint;
        cachedSites = new ArrayList<>(sites);
        // 0.1.147：建完写盘，下次冷启动直接读。
        if (fingerprint != null) writeDiskCache(fingerprint, files, sites);
        return sites;
    }

    // 0.1.156：强制重扫。localSites 回空时调一次：清掉内存缓存和磁盘缓存，
    // 下次 scan() 从头建 Site。否则一份空的缓存结果（指纹没变）会一直回空，
    // 首页源跟着空、兜底也没东西可换（run197/run198）。
    public synchronized List<Site> rescan() {
        cachedFingerprint = null;
        cachedSites = null;
        try {
            File cache = diskCacheFile();
            if (cache != null && cache.isFile()) cache.delete();
        } catch (Exception ignored) {
        }
        return scan();
    }

    // 0.1.147：扫描结果落盘（学 OK 的脚本扫描.json，但写 App 私有目录，不污染
    // 用户的文件夹）。存指纹 + 每站的路径/修改时间/大小/key/名/api。冷启动时内存
    // 缓存是空的，读盘命中就不用重建 130 个 Site 对象；文件增删改 → 指纹变 →
    // 失效重扫重写。格式：{"fingerprint":"...","entries":[{"path":...,
    // "modified":...,"size":...,"key":...,"name":...,"api":...}]}。
    private static final String DISK_CACHE = "script_scan.json";

    private File diskCacheFile() {
        try {
            return new File(App.get().getFilesDir(), DISK_CACHE);
        } catch (Exception e) {
            return null;
        }
    }

    private void writeDiskCache(String fingerprint, List<File> files, List<Site> sites) {
        try {
            File out = diskCacheFile();
            if (out == null) return;
            Map<String, File> byPath = new HashMap<>();
            for (File file : files) byPath.put(file.getAbsolutePath(), file);
            JsonObject root = new JsonObject();
            root.addProperty("fingerprint", fingerprint);
            JsonArray entries = new JsonArray();
            for (Site site : sites) {
                String api = site.getApi();
                if (api == null || !api.startsWith("file://")) continue;
                File file = byPath.get(api.substring(7));
                if (file == null) continue;
                JsonObject entry = new JsonObject();
                entry.addProperty("path", file.getAbsolutePath());
                entry.addProperty("modified", file.lastModified());
                entry.addProperty("size", file.length());
                entry.addProperty("key", site.getKey());
                entry.addProperty("name", site.getName());
                entry.addProperty("api", api);
                entries.add(entry);
            }
            root.add("entries", entries);
            try (FileOutputStream os = new FileOutputStream(out)) {
                os.write(App.gson().toJson(root).getBytes(StandardCharsets.UTF_8));
            }
        } catch (Exception ignored) {
        }
    }

    private List<Site> readDiskCache(String fingerprint) {
        try {
            File in = diskCacheFile();
            if (in == null || !in.isFile()) return null;
            String text;
            try (FileInputStream is = new FileInputStream(in); ByteArrayOutputStream os = new ByteArrayOutputStream()) {
                byte[] buffer = new byte[8192];
                int n;
                while ((n = is.read(buffer)) != -1) os.write(buffer, 0, n);
                text = new String(os.toByteArray(), StandardCharsets.UTF_8);
            }
            JsonObject root = App.gson().fromJson(text, JsonObject.class);
            if (root == null || !root.has("fingerprint")) return null;
            if (!fingerprint.equals(root.get("fingerprint").getAsString())) return null;
            JsonArray entries = root.getAsJsonArray("entries");
            if (entries == null) return null;
            List<Site> sites = new ArrayList<>();
            for (JsonElement element : entries) {
                JsonObject entry = element.getAsJsonObject();
                JsonObject object = new JsonObject();
                object.addProperty("key", entry.get("key").getAsString());
                object.addProperty("name", entry.get("name").getAsString());
                object.addProperty("type", 3);
                object.addProperty("api", entry.get("api").getAsString());
                Site site = Site.objectFrom(object, "");
                // 0.1.151：缓存里有地址对不上真实文件的站，整份缓存作废、回退到重新扫文件夹。
                // 坏缓存不进内存，首页就不会拿坏地址去建爬虫（run179/run180：删接口重导才好，
                // 就是因为重导重建了记录；这里让 app 自己重建，不用用户动手）。
                if (!isLocalFileApi(site.getApi())) return null;
                sites.add(site);
            }
            return sites;
        } catch (Exception ignored) {
            return null;
        }
    }

    // 0.1.151：盘里恢复出来的站地址必须能对应到磁盘上真实存在的文件。
    // Site.objectFrom 会过 UrlUtil.convert，file:// 在服务器起着时会被转成本机
    // http /file/ 地址，两种形态都要认；认不到就是缓存坏了，整份作废。
    private static boolean isLocalFileApi(String api) {
        if (api == null) return false;
        int idx = api.indexOf("/file/");
        if (idx >= 0) {
            try {
                String path = URLDecoder.decode(api.substring(idx + 6), "UTF-8");
                if (new File(path).isFile()) return true;
            } catch (Exception ignored) {
            }
        }
        if (api.startsWith("file://")) {
            return new File(api.substring(7)).isFile();
        }
        return false;
    }

    private String fingerprint(List<File> files) {
        try {
            StringBuilder sb = new StringBuilder();
            for (String folder : getFolders()) sb.append(folder).append('\n');
            for (String path : getFiles()) sb.append(path).append('\n');
            for (File file : files) sb.append(file.getAbsolutePath()).append('|').append(file.lastModified()).append('|').append(file.length()).append('\n');
            return sb.toString();
        } catch (Exception e) {
            return null;
        }
    }

    private List<Site> buildSites(List<File> files) {
        List<Site> sites = new ArrayList<>();
        Set<String> keys = new HashSet<>();
        for (File file : files) {
            String name = file.getName();
            String base = name.substring(0, name.lastIndexOf('.'));
            String key = "script_" + base;
            if (!keys.add(key)) continue;
            JsonObject object = new JsonObject();
            object.addProperty("key", key);
            object.addProperty("name", base + (name.toLowerCase().endsWith(".py") ? "[py]" : "[js]"));
            object.addProperty("type", 3);
            object.addProperty("api", "file://" + file.getAbsolutePath());
            sites.add(Site.objectFrom(object, ""));
        }
        return sites;
    }
}
