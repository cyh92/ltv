package com.fongmi.android.tv.utils;

import com.fongmi.android.tv.App;
import com.fongmi.android.tv.bean.Site;
import com.github.catvod.utils.Prefers;
import com.google.gson.JsonObject;
import com.google.gson.reflect.TypeToken;

import java.io.File;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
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
        List<Site> sites = buildSites(files);
        cachedFingerprint = fingerprint;
        cachedSites = new ArrayList<>(sites);
        return sites;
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
