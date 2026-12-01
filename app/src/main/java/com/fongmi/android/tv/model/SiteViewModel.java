package com.fongmi.android.tv.model;

import android.text.TextUtils;
import android.util.Log;

import androidx.lifecycle.LiveData;
import androidx.lifecycle.MutableLiveData;
import androidx.lifecycle.ViewModel;

import com.fongmi.android.tv.App;
import com.fongmi.android.tv.Constant;
import com.fongmi.android.tv.R;
import com.fongmi.android.tv.api.SiteApi;
import com.fongmi.android.tv.api.config.VodConfig;
import com.fongmi.android.tv.bean.Result;
import com.fongmi.android.tv.bean.Site;
import com.fongmi.android.tv.exception.SpiderLoadException;
import com.fongmi.android.tv.utils.ConfigManager;
import com.fongmi.android.tv.utils.HomeResultCache;
import com.fongmi.android.tv.utils.Notify;
import com.fongmi.android.tv.utils.ResUtil;
import com.github.catvod.utils.Task;
import com.google.common.util.concurrent.FluentFuture;
import com.google.common.util.concurrent.ListenableFuture;
import com.google.common.util.concurrent.MoreExecutors;

import java.io.File;
import java.io.FileOutputStream;
import java.io.PrintWriter;
import java.io.StringWriter;
import java.nio.charset.StandardCharsets;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.Callable;
import java.util.concurrent.CancellationException;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicInteger;

public class SiteViewModel extends ViewModel {

    private final MutableLiveData<Result> result;
    private final MutableLiveData<Result> search;
    private final MutableLiveData<Result> action;

    private final ViewModelTaskRunner<TaskType> tasks;
    private final ViewModelSearchRunner searches;

    /** 首页内存缓存：key = 接口身份（activeId）+ 首页源 key。只放内存，退出即丢；只用来先显示，后台一定再拉一次（见 homeContent）。 */
    // 0.1.127：换成 ConcurrentHashMap——内存缓存现在会被多个后台线程同时读写
    // （拉新任务、磁盘读任务），HashMap 在这里不安全。
    private final Map<String, Result> homeCache = new ConcurrentHashMap<>();

    // 0.1.110 B(a)：首页请求的世代号。每次发起新的首页请求或切到分类/详情/搜索
    // （execute）时 +1；只有与当前世代号一致、且取回的仍是当前首页源的请求，
    // 才把结果推给界面；过期的只进缓存（切回该站时秒出），不覆盖当前界面。
    private final AtomicInteger homeEpoch = new AtomicInteger();
    private final List<ListenableFuture<?>> homeFutures = new ArrayList<>();

    // 0.1.159：切换的世代号。只在用户切接口/改配置/选源/冷启动时 +1（beginSwitch），
    // 同一次切换里首页源换了（配置提交重置）不 +1。每次贴首页内容都写上当时的
    // 世代号，界面只显示当前世代号的内容——迟到的旧内容（上次切换的缓存/拉取）
    // 直接丢掉，tab/片源条/分类/海报永远是同一次切换的。homeEpoch 是每次首页
    // 请求的世代号（去重用），这个是每次用户切换的世代号（显示用），别混。
    private final AtomicInteger switchGen = new AtomicInteger();

    /** 0.1.159：新一次切换开始，世代号 +1，返回新的世代号。点 tab/面板选接口、改配置、选源、冷启动时调。 */
    public int beginSwitch() {
        return switchGen.incrementAndGet();
    }

    /** 0.1.159：当前切换的世代号（界面显示点用它核对）。 */
    public int getSwitchGen() {
        return switchGen.get();
    }

    // 0.1.153：本地文件夹首页源兜底。首页源 8 秒没回来（卡住）或加载失败且无缓存时，
    // 自动换文件夹里下一个源，最多试 3 个源；换了就告诉用户；都打不开就明说，
    // 不再悄悄空白。只对本地文件夹/单文件接口生效（在线接口的首页源由配置定，不自动换）。
    private static final long FALLBACK_TIMEOUT_MS = 8000;
    private static final int FALLBACK_MAX_TRIES = 3;
    // 兜底状态会被主线程（homeContent、计时）和后台线程（加载成功/失败回调）同时读写，
    // 用并发集合 + AtomicInteger + volatile 保可见性，不另加锁（只做简单的标志/计数）。
    private final Set<String> fallbackTried = ConcurrentHashMap.newKeySet();
    private final AtomicInteger fallbackTries = new AtomicInteger();
    private volatile boolean fallbackActive = false;
    private volatile String fallbackExpectKey;
    private int fallbackEpoch = -1;
    private String fallbackHomeKey;
    private volatile boolean fallbackLoadDone;
    private final Runnable fallbackRunnable = this::onFallbackTimeout;

    // 0.1.154：正在跑的那次首页加载的 homeCacheKey。冷启动时 homeContent() 会连调好几次，
    // 以前每次都增世代号、取消旧 future、重挂兜底计时——一次要 25–30 秒的加载还没跑完
    // 就被下一次取消重来，超时/兜底永远等不到触发，回来晚了的结果还被世代号悄悄丢掉
    // （这就是本地文件夹“有时好、有时坏、坏了还悄悄空白”的根因）。现在同一 key 的加载
    // 已在跑时直接返回，不取消、不重算计时，让第一次加载一次跑完；只在首页源真换了、
    // 或用户亲手点 tab 强制重载（force）时才取消重来。
    private volatile String inFlightHomeKey;
    // 0.1.154：在跑那次加载的世代号。回调里清标记时只认这个世代——旧加载被强制重载
    // 取消后，它的回调回来不能清掉新加载的标记（同 key 时会误清）。
    private volatile int inFlightEpoch = -1;

    public SiteViewModel() {
        result = new MutableLiveData<>();
        search = new MutableLiveData<>();
        action = new MutableLiveData<>();
        tasks = new ViewModelTaskRunner<>(TaskType.class);
        searches = new ViewModelSearchRunner();
    }

    public LiveData<Result> getResult() {
        return result;
    }

    public LiveData<Result> getSearch() {
        return search;
    }

    public LiveData<Result> getAction() {
        return action;
    }

    public SiteViewModel init() {
        search.setValue(null);
        result.setValue(null);
        action.setValue(null);
        return this;
    }

    /**
     * 0.1.157：点 tab 切接口时，先把目标接口上次首页源的磁盘缓存贴上来，
     * 点下去立刻是新接口的内容，不用等配置加载完再拉。只贴磁盘里有的，
     * 没有就不动（走正常加载）。缓存是上次成功加载的，不会错源；
     * 随后配置加载完还会再拉一次新的，回来再替换。
     * 用记录的首页源 key 拼缓存 key（和切换时 selectHomeSite 选的同一个源，
     * 都是先取记录的首页源），对不上就贴不到、也不乱贴。
     */
    public void showCachedHomeFor(ConfigManager.Sub sub) {
        if (sub == null) return;
        String homeKey = ConfigManager.getLastHomeSiteKey(sub.id);
        if (homeKey == null) homeKey = ConfigManager.getLastHomeSiteKeyByLink(sub.link);
        if (homeKey == null) return;
        String cacheKey = sub.id + "|" + homeKey;
        // 0.1.159：贴上去之前写上这次切换的世代号（点 tab 时 beginSwitch 刚 +1）。
        // postValue 是异步投递，点得快时这份缓存可能在下次切换后才送到，界面按
        // 世代号核对，旧的直接丢掉，不盖掉新接口。
        int gen = switchGen.get();
        try {
            Result disk = HomeResultCache.get(cacheKey);
            if (disk != null) {
                // 0.1.158：贴上去之前写上这份内容的身份证（就是读缓存用的 key），
                // 界面按它显示/拉分区。以前不带身份证，贴上去时首页刚被清掉，
                // 分区拿空 key 去拉，报 NullPointerException。
                disk.setHomeCacheKey(cacheKey);
                disk.setHomeGen(gen);
                homeCache.putIfAbsent(cacheKey, disk);
                result.postValue(disk);
            }
        } catch (Exception ignored) {
        }
    }

    public void homeContent() {
        homeContent(false);
    }

    /**
     * @param force true = 用户亲手点 tab/重试，强制取消在跑的加载重来一次；
     *              false = 系统触发（冷启动补拉、事件刷新），同一首页源已有加载在跑时直接返回。
     */
    public void homeContent(boolean force) {
        Site home = VodConfig.get().getHome();
        String key = homeCacheKey(home);
        // 0.1.159：这轮加载的世代号（这轮所有贴上去的内容都写它）。postValue 异步投递，
        // 这份内容可能在下次切换后才送到，界面按世代号核对，旧的直接丢掉。
        int gen = switchGen.get();
        Result cached = homeCache.get(key);
        // 先显示缓存（切回已打开过的接口秒出内容），同时一定再拉一次新的，回来后更新缓存并刷新界面。
        // 0.1.158：贴之前写上身份证（就是这份缓存的 key），界面按它显示/拉分区。
        if (cached != null) {
            cached.setHomeCacheKey(key);
            cached.setHomeGen(gen);
            result.postValue(cached);
        }
        // 0.1.154：去重。同一 key 的加载已在跑、又不是强制重载，直接返回——
        // 不增世代号、不取消旧 future、不动兜底计时。冷启动连调几次都只认第一次，
        // 30 秒超时和 8 秒兜底都从第一次开始算，不被重置。
        if (!force && key != null && key.equals(inFlightHomeKey) && !homeFutures.isEmpty()) {
            return;
        }
        // 0.1.110 B(a)：首页请求不再走共享的 tasks runner（它每种类型只有一个槽，
        // 新任务会取消旧的；5 秒点一个新站、首页要 10–20 秒时，永远等不到完成）。
        // 这里直接用 Task.submit 起请求，各站的请求互不取消、先出哪个算哪个；
        // 世代号 + 当前首页源双重校验，只让“最新、且仍是当前站”的那次推界面。
        int epoch = homeEpoch.incrementAndGet();
        // 0.1.132（觅影 MY-4）：新首页请求先取消旧的未完成请求。旧请求跑完回来也会因世代号
        // 丢弃，但不取消会占着线程池、拖慢新请求；被取消的旧请求不写缓存（回调里先判
        // CancellationException 直接返回，见下面 error 分支）。只取消 homeFutures
        // （首页的磁盘读+拉新），分类/详情走 tasks runner 不受影响。
        synchronized (homeFutures) {
            for (ListenableFuture<?> old : homeFutures) old.cancel(true);
            homeFutures.clear();
        }
        // 0.1.154：记下这次加载的 key 和世代号，后面重复调用靠它去重；加载结束（成功/失败回调里）再清掉。
        inFlightHomeKey = key;
        inFlightEpoch = epoch;
        // 0.1.153：兜底链管理。兜底换源后重进来的那次，当前首页源就是刚换到的那个，
        // 是链的延续，不重置；否则是用户手动切源/切接口/重新加载，全新的一条链，重置。
        boolean isLocal = isLocalInterface();
        if (fallbackActive) {
            if (fallbackExpectKey == null || home == null || !fallbackExpectKey.equals(home.getKey())) {
                fallbackActive = false;
                fallbackTried.clear();
                fallbackTries.set(0);
            }
            fallbackExpectKey = null;
        }
        if (!fallbackActive) {
            fallbackTried.clear();
            fallbackTries.set(0);
        }
        // 0.1.153：撤掉上一轮的兜底计时（新一轮加载开始，旧计时作废），本轮还没回来。
        App.removeCallbacks(fallbackRunnable);
        fallbackLoadDone = false;
        boolean diskHit = false;
        // 0.1.141：内存没命中时直接读磁盘缓存（上次的首页），同步读、当场贴。0.1.127 是
        // 放后台线程读、读到再用世代号校验，但切接口/冷启动时 homeContent 会连调好几次，
        // 世代号一变、线程池一忙，磁盘那份就被丢掉或超时，首页只剩转圈（文件夹切过去
        // 13–17 秒才出内容就是这么来的）。磁盘文件是本地小 JSON，同步读只花几毫秒；
        // 读到就先显示，后台拉新的到了再替换。
        if (cached == null) {
            try {
                Result disk = HomeResultCache.get(key);
                // 0.1.150：诊断用——切文件夹后磁盘到底命中没命中，下次看 logcat 的 HomeCache 行就知道。
                Log.i("HomeCache", "disk " + (disk != null ? "hit" : "miss") + " key=" + key);
                if (disk != null && isCurrentHome(home)) {
                    // 0.1.158：贴之前写上身份证（就是读磁盘用的 key），界面按它显示/拉分区。
                    disk.setHomeCacheKey(key);
                    disk.setHomeGen(gen);
                    if (homeCache.putIfAbsent(key, disk) == null) {
                        result.postValue(disk);
                        diskHit = true;
                    }
                }
            } catch (Exception ignored) {
            }
        }
        // 0.1.153：本地文件夹且没有任何缓存可显示时，才挂 8 秒兜底计时。
        // 有缓存时界面已有内容，不会空白，不用兜底。
        if (isLocal && cached == null && !diskHit) {
            fallbackEpoch = epoch;
            fallbackHomeKey = home == null ? null : home.getKey();
            App.post(fallbackRunnable, FALLBACK_TIMEOUT_MS);
        }
        FluentFuture<Result> future = FluentFuture.from(Task.submit(() -> {
            Result fresh = SiteApi.homeContent(home);
            // 0.1.133：只有带视频列表的结果才进缓存。“有分类没视频”的空结果不缓存——
            // 它不是可显示的内容，缓存它会毒化 hasHomeCache：之后真出错也只弹一句“显示
            // 上次的内容”、不走 handleError（0.1.132 可见报错被吞的另一条路），冷启动
            // 还会一直贴着这份空结果。空结果照常 post 给界面（分类 chips 正常显示），
            // 只是不进内存/磁盘缓存，下次一定重新拉。
            if (fresh != null && !fresh.getList().isEmpty()) {
                homeCache.put(key, fresh);
                // 0.1.127：拉新的成功也写一份到磁盘，下次冷启动先显示它。
                HomeResultCache.put(key, fresh);
            }
            return fresh;
        }, Constant.TIMEOUT_VOD));
        synchronized (homeFutures) {
            homeFutures.add(future);
        }
        future.addCallback(Task.callback(fresh -> {
            removeHomeFuture(future);
            // 0.1.154：这次加载跑完了，清掉在跑标记；只认这次的世代号和 key，
            // 免得旧加载的回调清掉后一次新加载的标记（强制重载同 key 时会误清）。
            if (epoch == inFlightEpoch && key != null && key.equals(inFlightHomeKey)) {
                inFlightHomeKey = null;
                inFlightEpoch = -1;
            }
            if (epoch == homeEpoch.get() && isCurrentHome(home)) {
                // 0.1.155：完全空的结果（没分类、没视频、没报错）当成失败，不当成功贴上去。
                // run195：4K河豚冷启动回来就是空的，app 照单全收——收了转圈、撤了 8 秒
                // 兜底、撤了 15 秒看门狗，全程静默空白。空结果不进缓存（0.1.133），也不
                // 该当成成功。本地文件夹且无缓存时走兜底换下一个源；有缓存时留着缓存内容
                // 只提示一句；都换不动就明说“无内容”，不再悄悄空白。
                boolean empty = fresh == null || (fresh.getTypes().isEmpty() && fresh.getList().isEmpty() && TextUtils.isEmpty(fresh.getMsg()));
                if (empty) {
                    logEmptyHome(home, fresh);
                    App.removeCallbacks(fallbackRunnable);
                    fallbackLoadDone = true;
                    // 0.1.156：首页源本身就是空的（文件夹没扫到源），明说，别只弹“无内容”。
                    // run197/run198：空首页源时有时无，兜底也没东西可换，用户只看到空白+“无内容”，
                    // 不知道是文件夹没扫到源。
                    boolean noHome = home == null || home.isEmpty();
                    if (hasHomeCache(key)) {
                        final String toast = ResUtil.getString(R.string.error_home_keep_cache) + "：无内容";
                        App.post(() -> Notify.show(toast));
                        fallbackActive = false;
                    } else if (isLocal && tryFallback(home, "没内容")) {
                        return;
                    } else {
                        fallbackActive = false;
                        String msg = noHome ? "这个文件夹里没扫到源" : "无内容";
                        Result err = Result.error(msg);
                        err.setHomeGen(gen);
                        result.postValue(err);
                        App.post(() -> Notify.show(msg));
                    }
                    return;
                }
                // 0.1.153：这轮加载有结果了，撤掉兜底计时、结束兜底链。
                App.removeCallbacks(fallbackRunnable);
                fallbackLoadDone = true;
                fallbackActive = false;
                // 0.1.133：分类回来了、视频列表却是空的——这就是 4K咕噜在 0.1.131/0.1.132
                // 上的症状（chips 都在、内容空、无报错、无文件）。这不是抛错，是爬虫正常
                // 返回了空列表，所以 handleError 永远走不到。空列表不当成错来报（不 toast、
                // 不进错误分支），但要留一份诊断文件（load-empty-*.txt，和 load-error 同
                // 目录），不然下次还是定不准是哪一步空了。
                if (fresh != null && !fresh.getTypes().isEmpty() && fresh.getList().isEmpty()) {
                    logEmptyHome(home, fresh);
                    // 0.1.157：有分类没视频也当成失败走兜底（本地文件夹且无缓存时换下一个源）。
                    // 4K咕噜/免扫就是这样：分类回来了、视频一个没有，之前只记文件不换源，
                    // 用户只能手动一个个换。有缓存时留着缓存内容（不换），只记文件。
                    if (isLocal && !hasHomeCache(key) && tryFallback(home, "没内容")) {
                        return;
                    }
                }
                // 0.1.158：贴上去之前写上这份内容的身份证（就是这次加载的 key），
                // 界面按它显示/拉分区，不再读全局首页。
                // 0.1.159：同时写上这次加载的世代号，界面只认当前世代号的内容。
                if (fresh != null) {
                    fresh.setHomeCacheKey(key);
                    fresh.setHomeGen(gen);
                }
                result.postValue(fresh);
            }
        }, error -> {
            removeHomeFuture(future);
            // 0.1.154：同上，加载结束（取消/超时/失败）都清掉在跑标记，只认这次的世代号和 key。
            if (epoch == inFlightEpoch && key != null && key.equals(inFlightHomeKey)) {
                inFlightHomeKey = null;
                inFlightEpoch = -1;
            }
            if (error instanceof CancellationException) return;
            if (epoch == homeEpoch.get() && isCurrentHome(home)) {
                // 0.1.153：这轮加载出错了，撤掉兜底计时。
                App.removeCallbacks(fallbackRunnable);
                fallbackLoadDone = true;
                // 0.1.129：拉取失败/超时不清空首页——当前首页源有缓存（内存或磁盘）时
                // 留着缓存内容，只 toast 一句；只有内存和磁盘都没有当前源缓存时，
                // 才按原来那样 post error/empty。判断以当前首页源的 key 为准，不拿错源的缓存顶。
                if (hasHomeCache(key)) {
                    // 0.1.133：有缓存时也写诊断文件并带上错误详情——0.1.132 的可见报错在这里
                    // 会被吞掉：缓存里可能是一份“有分类没视频”的空结果（0.1.127–0.1.132 会把
                    // 它当成功缓存），之后真出错也只弹一句“显示上次的内容”，不写文件、不说错
                    // 在哪。缓存内容照常留着显示，但失败本身要可见、可查。
                    logErrorFile("load-error", error);
                    String detail = error.getClass().getSimpleName();
                    if (error.getMessage() != null && !error.getMessage().isEmpty()) detail += ": " + error.getMessage();
                    if (detail.length() > 100) detail = detail.substring(0, 100) + "…";
                    final String toast = ResUtil.getString(R.string.error_home_keep_cache) + "：" + detail;
                    App.post(() -> Notify.show(toast));
                    error.printStackTrace();
                    fallbackActive = false;
                } else {
                    // 0.1.153：本地文件夹且无缓存，加载失败就试下一个源，而不是直接报错空白。
                    if (isLocal && tryFallback(home, "打不开")) return;
                    fallbackActive = false;
                    handleError(TaskType.RESULT, result, error, gen, null);
                }
            } else error.printStackTrace();
        }), MoreExecutors.directExecutor());
        // 0.1.147：删掉 0.1.146 的世代号看门狗（见 VodFragment 的界面层看门狗）。
        // 根因：冷启动时 homeContent() 会连调好几次，每次世代号 +1、旧请求被取消，
        // 看门狗每次都被新世代顶掉——到 15 秒时没有一个看门狗的世代号还对得上，
        // run171 录屏里 55 秒空白、超时提示一次都没出来。看门狗改到界面层按
        // “界面上有没有内容”判，不看世代号、不看 future，连调也顶不掉它。
    }

    private void removeHomeFuture(ListenableFuture<?> future) {
        synchronized (homeFutures) {
            homeFutures.remove(future);
        }
    }

    private static boolean isCurrentHome(Site home) {
        Site current = VodConfig.get().getHome();
        return current != null && home != null && current.getKey().equals(home.getKey());
    }

    // 0.1.153：当前接口是不是本地文件夹/单文件（兜底只对这种接口生效）。
    private boolean isLocalInterface() {
        ConfigManager.Sub active = ConfigManager.getActiveSub();
        return active != null && (active.isFolder() || active.isFile());
    }

    // 0.1.153：8 秒兜底计时到了，当前这轮还没回来，换下一个源。
    private void onFallbackTimeout() {
        if (fallbackLoadDone) return;
        if (fallbackEpoch != homeEpoch.get()) return;
        Site home = VodConfig.get().getHome();
        if (home == null || fallbackHomeKey == null || !fallbackHomeKey.equals(home.getKey())) return;
        if (!isLocalInterface()) return;
        // 取消当前这轮挂住的请求（它回来也会因世代号被丢弃），再换源。
        synchronized (homeFutures) {
            for (ListenableFuture<?> old : homeFutures) old.cancel(true);
            homeFutures.clear();
        }
        if (tryFallback(home, "没反应")) return;
        // 没得换了：明说，不再悄悄空白。
        fallbackActive = false;
        App.post(() -> Notify.show("这几个源都打不开"));
    }

    // 0.1.153：试文件夹里下一个源。返回 true 表示已换源（新一轮加载会接着跑），
    // 返回 false 表示没得换了（调用方按原来那样报错/提示）。
    // 0.1.155：reason 是换源的原因词（“没反应”/“打不开”/“没内容”），直接拼进提示。
    private boolean tryFallback(Site failedHome, String reason) {
        if (fallbackTries.get() >= FALLBACK_MAX_TRIES - 1) return false;
        if (!isLocalInterface()) return false;
        List<Site> sites = VodConfig.get().getSites();
        if (sites == null || sites.isEmpty()) return false;
        if (failedHome != null) fallbackTried.add(failedHome.getKey());
        Site next = nextFallbackSite(sites, failedHome);
        if (next == null) return false;
        fallbackTries.incrementAndGet();
        fallbackActive = true;
        fallbackExpectKey = next.getKey();
        String oldName = failedHome == null ? "" : failedHome.getName();
        String newName = next.getName();
        // 换源：走公开入口，记下来（下次开机直接用能用的这个），并发事件让界面刷新+重拉。
        VodConfig.get().setHome(next);
        String msg = oldName + reason + "，已换成" + newName;
        App.post(() -> Notify.show(msg));
        return true;
    }

    // 0.1.153：找下一个没试过的源。从当前首页源的下一个位置开始找，绕一圈，
    // 跳过已试过的和没真实地址的。找不到返回 null。
    private Site nextFallbackSite(List<Site> sites, Site failedHome) {
        int start = 0;
        if (failedHome != null) {
            for (int i = 0; i < sites.size(); i++) {
                if (failedHome.getKey().equals(sites.get(i).getKey())) {
                    start = i + 1;
                    break;
                }
            }
        }
        for (int n = 0; n < sites.size(); n++) {
            Site site = sites.get((start + n) % sites.size());
            if (site == null) continue;
            if (fallbackTried.contains(site.getKey())) continue;
            if (site.getApi() == null || site.getApi().isEmpty()) continue;
            return site;
        }
        return null;
    }

    /**
     * 0.1.129：当前首页源在内存缓存或磁盘缓存里有没有内容。key 必须是当前首页源的
     * homeCacheKey（activeId + 首页源 key），不错源。拉取失败/超时时用它决定要不要
     * post error/empty——有缓存就留着缓存内容。磁盘读是同步的（本地小 JSON，几毫秒），
     * 失败回调（后台线程）和首页清屏判断（主线程，见下面的 hasHomeCache()）都会调。
     */
    private boolean hasHomeCache(String key) {
        if (homeCache.get(key) != null) return true;
        return HomeResultCache.get(key) != null;
    }

    /**
     * 0.1.150：当前首页源在内存或磁盘缓存里有没有可立即显示的内容。
     * VodFragment.homeContent() 用它决定要不要先清掉界面上旧源的内容：内存或磁盘
     * 任一有就先不清，等缓存贴上来替换旧内容，不闪空白；两个都没有才清掉转圈。
     * 磁盘读是同步的（本地小 JSON，几毫秒），0.1.141 起 homeContent() 本身也在主线
     * 程同步读磁盘，这里再读一次是同一份文件、可接受。
     */
    public boolean hasHomeCache() {
        Site home = VodConfig.get().getHome();
        if (home == null) return false;
        return hasHomeCache(homeCacheKey(home));
    }

    /**
     * 0.1.129：当前首页源在内存缓存里有没有可立即显示的内容。
     * 只看内存。0.1.150 起 VodFragment.homeContent() 的清屏判断改用 hasHomeCache()
     * （内存或磁盘），这里保留给只关心内存的调用方，行为不变。
     */
    public boolean hasHomeMemoryCache() {
        Site home = VodConfig.get().getHome();
        return home != null && homeCache.get(homeCacheKey(home)) != null;
    }

    /**
     * 0.1.126：首页缓存 key 改用接口身份（activeId）+ 首页源 key，不再绑配置 URL。
     * 以前 key 里是配置 URL：切文件夹接口时配置 URL 是上一个在线接口的，换个在线
     * 接口再切回文件夹就 miss；现在只要是同一个接口 + 同一个首页源就命中，切回秒出。
     * 不同接口下同名首页源也不会串（activeId 不同就是两个 key）。
     */
    private static String homeCacheKey(Site home) {
        return ConfigManager.getActiveId() + "|" + (home == null ? "" : home.getKey());
    }

    public void categoryContent(String key, String tid, String page, boolean filter, HashMap<String, String> extend) {
        // 0.1.159：拉回来的分区结果写上这次拉的首页源 key，界面按它核对——
        // 迟到的旧源分区（另一接口/旧首页源的）直接丢掉，不盖掉当前分区。
        // 报错也带这个 key（见 execute 的 homeKeyTag），报错清分区时同样核对。
        execute(TaskType.RESULT, result, () -> {
            Result r = SiteApi.categoryContent(key, tid, page, filter, extend);
            if (r != null) r.setHomeCacheKey(key);
            return r;
        }, key);
    }

    public void action(String key, String act) {
        execute(TaskType.ACTION, action, () -> SiteApi.action(key, act));
    }

    public void detailContent(String key, String id) {
        execute(TaskType.RESULT, result, () -> SiteApi.detailContent(key, id));
    }

    public void searchContent(Site site, String keyword, boolean quick, String page) {
        execute(TaskType.RESULT, result, new SearchTask(site, keyword, quick, page));
    }

    public void searchContent(List<Site> sites, String keyword, boolean quick) {
        searches.start(sites, site -> new SearchTask(site, keyword, quick, "1"), search::postValue);
    }

    private void execute(TaskType type, MutableLiveData<Result> liveData, Callable<Result> callable) {
        execute(type, liveData, callable, null);
    }

    // 0.1.159：带首页源身份证的版本。分类拉取（categoryContent）传这次拉的首页源 key，
    // 报错的结果也带上它，界面按它核对——迟到的旧源分区（报错会清掉分区）不会盖掉当前分区。
    private void execute(TaskType type, MutableLiveData<Result> liveData, Callable<Result> callable, String homeKeyTag) {
        // 0.1.110 B(a)：切到分类/详情/动作/搜索时，正在飞的首页请求就算回来也不再推界面
        // （避免把首页内容盖到分类/详情上）；它仍会进缓存。
        homeEpoch.incrementAndGet();
        // 0.1.159：这次任务提交时的切换世代号，报错的结果写上它，界面只认当前世代号的。
        int gen = switchGen.get();
        tasks.execute(type, Constant.TIMEOUT_VOD, callable, liveData::postValue, error -> handleError(type, liveData, error, gen, homeKeyTag));
    }

    private void handleError(TaskType type, MutableLiveData<Result> liveData, Throwable error, int gen, String homeKeyTag) {
        String message = Notify.getError(error);
        // 0.1.110 B(b)：超时原来在 Notify.getError 里没有映射，返回 null，
        // 界面只剩静默空白。超时改给明确提示，可重试。
        if (message == null && isTimeout(error)) message = ResUtil.getString(R.string.error_load_timeout);
        // 0.1.132：Notify.getError 只认 5 种错（模块缺失/Extract/JS 缺 Spider/JS 缺 cat.js/
        // 爬虫加载失败），别的错一律返回 null，以前就静默 post Result.empty()——界面只剩
        // “这里什么都没有”，不 toast、不存文件。0.1.131 的 4K咕噜就是这么静默失败的：
        // -1 端口错没了（不再报 Invalid request options），但 homeContent 里别的错
        // （比如 py 的 homeVideoContent 抛错）没人认，全被静默吞掉。现在认不出的错也写
        // 诊断文件（load-error-*.txt，和 spider-error-*.txt 同目录），并给一句可见的
        // 报错（异常类名+信息），不再静默空盒子。
        if (message == null) {
            String detail = error.getClass().getSimpleName();
            if (error.getMessage() != null && !error.getMessage().isEmpty()) detail += ": " + error.getMessage();
            if (detail.length() > 120) detail = detail.substring(0, 120) + "…";
            message = detail;
            logErrorFile("load-error", error);
        }
        // 0.1.110 A.2.3 断点二：JS 爬虫加载失败时只留“爬虫加载失败”一句，
        // 看不到是哪一行抛的。把完整异常栈写进诊断文件，保存成功就在 toast
        // 后追加一句，xu 下次失败时把文件发我，就能定准那一行。
        if (message != null && isSpiderLoadError(error) && logErrorFile("spider-error", error)) {
            message += "，" + ResUtil.getString(R.string.error_spider_saved_hint);
        }
        // 0.1.159：报错的结果也写上世代号（+ 分类拉取的首页源身份证），界面按它们核对，
        // 迟到的旧错不盖掉当前内容/分区。先写好再 post，postValue 是异步投递，写晚了会漏。
        Result err = message != null ? Result.error(message) : Result.empty();
        err.setHomeGen(gen);
        if (homeKeyTag != null) err.setHomeCacheKey(homeKeyTag);
        liveData.postValue(err);
        // message 在上面被多次赋值，不是 effectively final，lambda 不能直接捕获；用 final 副本。
        final String toast = message;
        if (type == TaskType.RESULT && toast != null) App.post(() -> Notify.show(toast));
        error.printStackTrace();
    }

    private static boolean isTimeout(Throwable error) {
        for (Throwable current = error; current != null; current = current.getCause()) {
            if (current instanceof TimeoutException) return true;
        }
        return false;
    }

    private static boolean isSpiderLoadError(Throwable error) {
        for (Throwable current = error; current != null; current = current.getCause()) {
            if (current instanceof SpiderLoadException) return true;
        }
        return false;
    }

    // 0.1.110 A.2.3 断点二：只留痕，不修引擎、不动 Module 的 import 解析。
    // 文件写在 app 外置存储目录（Android/data/com.zhulong.tv/files/，
    // 文件管理器可进），文件名带时间，如 spider-error-20261125-213000.txt，
    // 内容是完整异常栈（含 cause 链）。写失败返回 false，toast 不追加提示。
    // 0.1.132：改成带前缀的通用写文件（spider-error 给爬虫加载失败，
    // load-error 给 Notify.getError 认不出的其它加载失败），不再静默。
    private static boolean logErrorFile(String prefix, Throwable error) {
        try {
            File dir = App.get().getExternalFilesDir(null);
            if (dir == null) return false;
            String stamp = new SimpleDateFormat("yyyyMMdd-HHmmss", Locale.getDefault()).format(new Date());
            File file = new File(dir, prefix + "-" + stamp + ".txt");
            StringWriter sw = new StringWriter();
            PrintWriter pw = new PrintWriter(sw);
            error.printStackTrace(pw);
            pw.flush();
            String head = "time: " + new SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.getDefault()).format(new Date()) + "\n";
            // 0.1.151：诊断里记下当前首页源的 key/名/地址。爬虫加载失败时只看异常栈
            // 不知道是哪条地址坏了（run179/run180 的“no scheme”就是缺这一行）；
            // 下次再有这种错，把这个文件发来就能直接看到坏地址。
            Site home = VodConfig.get().getHome();
            if (home != null) head += "site: " + home.getKey() + " | " + home.getName() + "\napi: " + home.getApi() + "\n";
            try (FileOutputStream out = new FileOutputStream(file)) {
                out.write((head + sw.toString()).getBytes(StandardCharsets.UTF_8));
            }
            return true;
        } catch (Exception e) {
            e.printStackTrace();
            return false;
        }
    }

    // 0.1.133：首页“有分类没视频”的诊断文件。爬虫正常返回空列表时没有任何异常，
    // handleError 走不到、toast 和 load-error 都不会有；只留这份文件，记下当时
    // 是哪个源、回了几个分类、视频列表是不是空、结果的原始 JSON，xu 发我就能定准。
    // 不 toast——空列表本身不是错（有的源首页本来就没视频），只留痕。
    // 0.1.155：完全空（没分类、没视频、没报错）也走这里记文件。run195 就是完全空，
    // 之前只记有分类没视频，完全空一点痕迹都没留。fresh 可能为 null（Task 直接
    // 回了 null），按 0 个分类、0 个视频记。
    private static void logEmptyHome(Site home, Result fresh) {
        try {
            File dir = App.get().getExternalFilesDir(null);
            if (dir == null) return;
            String stamp = new SimpleDateFormat("yyyyMMdd-HHmmss", Locale.getDefault()).format(new Date());
            File file = new File(dir, "load-empty-" + stamp + ".txt");
            StringBuilder sb = new StringBuilder();
            sb.append("time: ").append(new SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.getDefault()).format(new Date())).append("\n");
            sb.append("site: ").append(home == null ? "" : home.getKey()).append(" / ").append(home == null ? "" : home.getName()).append("\n");
            sb.append("activeId: ").append(ConfigManager.getActiveId()).append("\n");
            int typeCount = fresh == null ? 0 : fresh.getTypes().size();
            int listCount = fresh == null ? 0 : fresh.getList().size();
            sb.append("types: ").append(typeCount);
            if (fresh != null) for (com.fongmi.android.tv.bean.Class type : fresh.getTypes()) sb.append(" [").append(type.getTypeId()).append(":").append(type.getTypeName()).append("]");
            sb.append("\n");
            sb.append("list: ").append(listCount).append("\n");
            if (fresh == null || (typeCount == 0 && listCount == 0)) {
                sb.append("note: homeContent returned a completely empty result (no categories, no videos, no error)\n");
            } else {
                sb.append("note: homeContent returned categories but an empty video list (no exception thrown)\n");
            }
            sb.append("result: ").append(fresh == null ? "null" : fresh.toString()).append("\n");
            try (FileOutputStream out = new FileOutputStream(file)) {
                out.write(sb.toString().getBytes(StandardCharsets.UTF_8));
            }
        } catch (Exception e) {
            e.printStackTrace();
        }
    }

    public void stopSearch() {
        searches.stop();
    }

    @Override
    protected void onCleared() {
        stopSearch();
        tasks.cancelAll();
        synchronized (homeFutures) {
            for (ListenableFuture<?> future : homeFutures) future.cancel(true);
            homeFutures.clear();
        }
    }

    private record SearchTask(Site site, String keyword, boolean quick, String page) implements Callable<Result> {

        @Override
        public Result call() throws Exception {
            if (quick && !site.isQuickSearch()) return Result.empty();
            return SiteApi.searchContent(site, keyword, quick, page);
        }
    }

    private enum TaskType {RESULT, ACTION}
}
