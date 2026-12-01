package com.fongmi.android.tv.ui.fragment;

import android.content.res.ColorStateList;
import android.text.TextUtils;
import android.view.LayoutInflater;
import android.view.View;
import android.view.ViewGroup;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.lifecycle.ViewModelProvider;
import androidx.recyclerview.widget.GridLayoutManager;
import androidx.recyclerview.widget.ItemTouchHelper;
import androidx.recyclerview.widget.RecyclerView;
import androidx.viewbinding.ViewBinding;

import com.fongmi.android.tv.App;
import com.fongmi.android.tv.R;
import com.fongmi.android.tv.api.config.VodConfig;
import com.fongmi.android.tv.bean.Class;
import com.fongmi.android.tv.bean.Config;
import com.fongmi.android.tv.bean.Filter;
import com.fongmi.android.tv.bean.Result;
import com.fongmi.android.tv.bean.Site;
import com.fongmi.android.tv.bean.Value;
import com.fongmi.android.tv.bean.Vod;
import com.fongmi.android.tv.databinding.FragmentVodBinding;
import com.fongmi.android.tv.event.CastEvent;
import com.fongmi.android.tv.event.RefreshEvent;
import com.fongmi.android.tv.event.StateEvent;
import com.fongmi.android.tv.impl.Callback;
import com.fongmi.android.tv.impl.ConfigListener;
import com.fongmi.android.tv.impl.FilterListener;
import com.fongmi.android.tv.impl.SiteListener;
import com.fongmi.android.tv.model.SiteViewModel;
import com.fongmi.android.tv.ui.activity.ConfigActivity;
import com.fongmi.android.tv.ui.activity.HistoryActivity;
import com.fongmi.android.tv.ui.activity.SearchActivity;
import com.fongmi.android.tv.ui.activity.VideoActivity;
import com.fongmi.android.tv.ui.activity.WebActivity;
import com.fongmi.android.tv.ui.adapter.IfaceTabAdapter;
import com.fongmi.android.tv.ui.adapter.SectionAdapter;
import com.fongmi.android.tv.ui.adapter.TypeAdapter;
import com.fongmi.android.tv.ui.base.BaseFragment;
import com.fongmi.android.tv.ui.dialog.FilterDialog;
import com.fongmi.android.tv.ui.dialog.IfaceSheetDialog;
import com.fongmi.android.tv.ui.dialog.ReceiveDialog;
import com.fongmi.android.tv.ui.dialog.SiteDialog;
import com.fongmi.android.tv.ui.dialog.SitePickDialog;
import com.fongmi.android.tv.utils.CheckStore;
import com.fongmi.android.tv.utils.ConfigManager;
import com.fongmi.android.tv.utils.Notify;
import com.fongmi.android.tv.utils.SourceChecker;
import com.google.android.material.dialog.MaterialAlertDialogBuilder;

import org.greenrobot.eventbus.EventBus;
import org.greenrobot.eventbus.Subscribe;
import org.greenrobot.eventbus.ThreadMode;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

public class VodFragment extends BaseFragment implements ConfigListener, SiteListener, FilterListener, TypeAdapter.OnClickListener,
        SectionAdapter.OnClickListener, IfaceTabAdapter.OnClickListener, IfaceSheetDialog.OnSelectListener, IfaceSheetDialog.OnOrderChangedListener,
        IfaceTabAdapter.OnTabOrderChangedListener {

    private FragmentVodBinding mBinding;
    private SiteViewModel mViewModel;
    private TypeAdapter mAdapter;
    private SectionAdapter mSectionAdapter;
    private IfaceTabAdapter mIfaceAdapter;
    private GridLayoutManager mIfaceLayoutManager;
    private Result mResult;
    private FolderFragment mFocused;
    private Class mFocusedType;
    private final Set<String> mObservedSections = new HashSet<>();
    private boolean mAutoFirst = true;

    // 0.1.158：当前显示的那份首页内容属于哪个首页源（从 Result 的身份证里取）。
    // setAdapter / loadSection / 片源条都按它走，不再读随时会变的全局首页。
    private String mDisplayedHomeKey;

    // 0.1.160：每个分区拉取是第几次切换时发起的（类型 id → 世代号）。分区 Result
    // 不带世代号（它跑在另一个 ViewModel 实例上），只靠 mDisplayedHomeKey 核对会
    // 漏：新首页还没到之前，mDisplayedHomeKey 还是旧接口的，旧分区回来照样上屏。
    // 这里记下发起时的世代号，回来先核对，旧切换的分区直接丢掉。
    private final HashMap<String, Integer> mSectionGen = new HashMap<>();

    // 0.1.147：界面层首页看门狗。只看“界面上有没有内容”，不看世代号、不看 future，
    // 所以 homeContent() 连调也顶不掉它。15 秒从第一次等开始算（mHomeWaiting 守着，
    // 等着的时候再调 homeContent() 不重置计时）；到时转圈还在、适配器里没内容，
    // 就给一句超时提示并停掉转圈，点已选中的 tab 可重试（0.1.146 的点 tab 重载已在）。
    // 有内存/磁盘缓存已显示内容时转圈已关，不触发。
    private boolean mHomeWaiting;
    private final Runnable mHomeWatchdog = () -> {
        mHomeWaiting = false;
        if (!isAdded() || mBinding == null) return;
        if (mBinding.progress.getRoot().getVisibility() == View.VISIBLE && mAdapter.getItemCount() == 0) {
            hideProgress();
            Notify.show(getString(R.string.error_load_timeout));
        }
    };

    private void armHomeWatchdog() {
        if (mHomeWaiting) return;
        mHomeWaiting = true;
        App.post(mHomeWatchdog, 15000);
    }

    private void disarmHomeWatchdog() {
        mHomeWaiting = false;
        App.removeCallbacks(mHomeWatchdog);
    }

    // 0.1.148：首页拉取已发起标志。冷启动补拉（requestHomeIfEmpty）只在“从没拉过”时才拉——
    // 在线接口的事件从后台线程来，注册后能收到，事件先到就把这位置上，补拉跳过，不重复拉。
    private boolean mHomeRequested;

    // 0.1.148：冷启动补拉的回调（排到主线程队尾，见 initView）。存成字段，onDestroyView 里能撤掉。
    private final Runnable mRequestHomeIfEmpty = () -> requestHomeIfEmpty();

    public static VodFragment newInstance() {
        return new VodFragment();
    }

    private boolean isFocused() {
        return mFocused != null;
    }

    private Site getHome() {
        return VodConfig.get().getHome();
    }

    private Site getSite() {
        return VodConfig.get().getSite(getHome().getKey());
    }

    @Override
    protected ViewBinding getBinding(@NonNull LayoutInflater inflater, @Nullable ViewGroup container) {
        return mBinding = FragmentVodBinding.inflate(inflater, container, false);
    }

    @Override
    protected void initView() {
        EventBus.getDefault().register(this);
        setRecyclerView();
        setViewModel();
        // 0.1.159：冷启动先定这次的世代号（只在全新进程、ViewModel 还没定过世代号时 +1；
        // 界面重建时 ViewModel 还在、世代号已定，不重复 +1，免得把留着的首页内容判成旧的）。
        // 之后所有贴上来的首页内容都带这个世代号，只认它的才上屏；冷启动恢复的磁盘缓存
        // 也要对上这个世代号，不对号的不显示、不留错位的状态。
        if (mViewModel.getSwitchGen() == 0) mViewModel.beginSwitch();
        showProgress();
        setSourceBar();
        refreshIfaceTabs();
        // 0.1.148：冷启动补拉，排到主线程队尾。文件夹接口冷启动时配置在 onCreate 里同步发
        // ConfigEvent.vod()，那时 fragment 还没注册，事件丢了，homeContent() 一次都没调过——
        // 40 秒空白转圈。view 建好、注册完后补一次（见 requestHomeIfEmpty）；排到队尾是让
        // 已排队的事件投递先跑，在线接口的事件从后台线程来、注册后能收到，先跑就不会重复拉。
        App.post(mRequestHomeIfEmpty);
    }

    @Override
    protected void initEvent() {
        mBinding.searchBtn.setOnClickListener(v -> SearchActivity.start(requireActivity()));
        // 0.1.127：历史图标（搜索与齿轮之间），点开现有的历史列表。
        mBinding.historyBtn.setOnClickListener(v -> HistoryActivity.start(requireActivity()));
        mBinding.settingsBtn.setOnClickListener(v -> ConfigActivity.start(requireActivity()));
        mBinding.sourceBar.setOnClickListener(v -> SitePickDialog.create().show(this));

        // 源管理（改名/删除/拖拽排序）仍保留：长按源条打开旧的 SiteDialog。
        mBinding.sourceBar.setOnLongClickListener(v -> {
            SiteDialog.create().change().show(this);
            return true;
        });

        mBinding.typeMenu.setOnClickListener(this::onTypeMenu);
        mBinding.top.setOnClickListener(this::onTop);
        mBinding.filter.setOnClickListener(this::onFilter);
    }

    private void setRecyclerView() {
        mBinding.ifaceTabs.setHasFixedSize(true);
        mBinding.ifaceTabs.setItemAnimator(null);
        mIfaceLayoutManager = new GridLayoutManager(requireContext(), 1);
        mBinding.ifaceTabs.setLayoutManager(mIfaceLayoutManager);
        mBinding.ifaceTabs.setAdapter(mIfaceAdapter = new IfaceTabAdapter(this));
        mIfaceAdapter.setOnTabOrderChangedListener(this::onTabOrderChanged);

        // 0.1.118：长按接口 tab 拖动换位置（左右拖，全部位不可拖，松手才存一次）。
        new ItemTouchHelper(new ItemTouchHelper.SimpleCallback(ItemTouchHelper.LEFT | ItemTouchHelper.RIGHT, 0) {

            @Override
            public int getMovementFlags(@NonNull RecyclerView recyclerView, @NonNull RecyclerView.ViewHolder viewHolder) {
                if (viewHolder.getAdapterPosition() == mIfaceAdapter.getItemCount() - 1) return 0;
                return super.getMovementFlags(recyclerView, viewHolder);
            }

            @Override
            public boolean onMove(@NonNull RecyclerView recyclerView, @NonNull RecyclerView.ViewHolder viewHolder, @NonNull RecyclerView.ViewHolder target) {
                int from = viewHolder.getAdapterPosition();
                int to = target.getAdapterPosition();
                if (from == mIfaceAdapter.getItemCount() - 1 || to == mIfaceAdapter.getItemCount() - 1) return false;
                mIfaceAdapter.onMove(from, to);
                return true;
            }

            @Override
            public void onSwiped(@NonNull RecyclerView.ViewHolder viewHolder, int direction) {
            }

            @Override
            public void clearView(@NonNull RecyclerView recyclerView, @NonNull RecyclerView.ViewHolder viewHolder) {
                super.clearView(recyclerView, viewHolder);
                mIfaceAdapter.dispatchOrderChanged();
            }
        }).attachToRecyclerView(mBinding.ifaceTabs);

        mBinding.type.setHasFixedSize(true);
        mBinding.type.setItemAnimator(null);
        mBinding.type.setAdapter(mAdapter = new TypeAdapter(this));
        mBinding.sections.setHasFixedSize(false);
        mBinding.sections.setItemAnimator(null);
        mBinding.sections.setAdapter(mSectionAdapter = new SectionAdapter(this));
    }

    private void setViewModel() {
        mViewModel = new ViewModelProvider(this).get(SiteViewModel.class);
        mViewModel.getResult().observe(getViewLifecycleOwner(), this::setAdapter);
        mViewModel.getAction().observe(getViewLifecycleOwner(), result -> WebActivity.handleAction(requireActivity(), result));
    }

    private void setAdapter(Result result) {
        // 0.1.159：显示点的核对——只认这次切换（当前世代号）的内容，迟到的旧内容直接丢掉。
        // postValue 是异步投递，连点三个接口时，上次切换的缓存/拉取可能在这次切换后才送到；
        // 以前没有这道门，旧内容直接盖掉新接口，tab/片源条/分类/海报就各说各的、还卡住不恢复。
        // 世代号只在用户切接口/改配置/选源/冷启动时 +1，同一次切换里首页源换了（配置提交重置）
        // 不 +1，所以同一代的新内容照常上屏。身份证里的接口也必须还是当前接口（切换失败
        // 回退时，失败那次的旧内容不能再上屏）。
        if (result == null) return;
        if (result.getHomeGen() != mViewModel.getSwitchGen()) return;
        String tag = result.getHomeCacheKey();
        if (!TextUtils.isEmpty(tag)) {
            int sep = tag.indexOf('|');
            if (sep > 0 && !tag.substring(0, sep).equals(ConfigManager.getActiveId())) return;
        }
        // 0.1.147：不管成功失败空结果，首页回来了就不用再等，看门狗撤掉。
        disarmHomeWatchdog();
        // 0.1.126：加载失败（有报错信息、没分类也没内容）时不动旧内容，只关转圈——
        // 报错 toast 已经由 ViewModel 发了，旧内容留着等回退加载完成再换；直接清空
        // 会闪一下空白。成功/空结果正常整体替换（addAll 现在先清后加）。
        if (result.getTypes().isEmpty() && result.getList().isEmpty() && !TextUtils.isEmpty(result.getMsg())) {
            hideProgress();
            return;
        }
        mAdapter.addAll(mResult = result);
        // 0.1.158：按这份内容自己的身份证（接口 + 首页源）定分区、拉分区。
        // 身份证没有（空结果、老缓存）才回退到全局首页；全局首页也是空的就跳过分区拉取。
        mDisplayedHomeKey = displayedHomeKey(result);
        List<Class> types = new ArrayList<>();
        for (int i = 0; i < mAdapter.getItemCount(); i++) types.add(mAdapter.get(i));
        mSectionAdapter.setSections(mDisplayedHomeKey == null ? "" : mDisplayedHomeKey, types);
        for (Class type : types) {
            if (type.isHome()) mSectionAdapter.setSectionItems(type, result.getList());
            else loadSection(type, mDisplayedHomeKey);
        }
        setFabVisible();
        hideProgress();
        showContent();
        setSourceBar();
        if (mAutoFirst && mAdapter.getItemCount() > 0 && !isFocused()) {
            mAutoFirst = false;
            onItemClick(0, mAdapter.get(0));
        }
    }

    // 0.1.158：从 Result 的身份证里取出首页源 key（身份证是 activeId + "|" + 首页源 key）。
    // 没有身份证时回退到全局首页；全局首页也没有时返回 null（调用方跳过分区拉取）。
    private String displayedHomeKey(Result result) {
        String tag = result == null ? null : result.getHomeCacheKey();
        if (!TextUtils.isEmpty(tag)) {
            int sep = tag.indexOf('|');
            if (sep >= 0 && sep + 1 < tag.length()) return tag.substring(sep + 1);
            if (sep < 0) return tag;
        }
        Site home = getHome();
        return home == null || home.isEmpty() ? null : home.getKey();
    }

    private void loadSection(Class type, String homeKey) {
        // 0.1.158：身份证是空的就跳过，不拿空地址调网络——这就是这次 NullPointerException 的调用点。
        // 以前这里读全局首页，首页刚被清掉时 key 是空的，空源传给 OkHttp 就崩。
        if (TextUtils.isEmpty(homeKey)) return;
        // 0.1.160：记下这次分区拉取是第几次切换发起的，回来按它核对（见 onSectionResult）。
        mSectionGen.put(type.getTypeId(), mViewModel.getSwitchGen());
        SiteViewModel vm = new ViewModelProvider(this).get("section_" + type.getTypeId(), SiteViewModel.class);
        if (mObservedSections.add(type.getTypeId())) {
            vm.getResult().observe(getViewLifecycleOwner(), result -> onSectionResult(type, result));
        }
        vm.categoryContent(homeKey, type.getTypeId(), "1", true, getExtend(type));
    }

    private void onSectionResult(Class type, Result result) {
        // 0.1.159：只接受当前显示的首页源拉回来的分区。连点切接口时，旧源的分区可能在
        // 新分区之后才回来（类型 id 还可能撞上），以前按类型 id 就直接盖，当前分区的
        // 海报就被旧源的盖掉、还卡住不恢复。现在按拉取时写的首页源 key 核对，对不上
        // 当前显示的首页源就直接丢掉。没带 key 的（老缓存/没走分类拉取的）按旧逻辑走，
        // 不误伤；报错的结果也带 key，错了清分区时同样核对。
        if (result == null) return;
        // 0.1.160：先核世代号。发起时记的世代号和当前对不上，就是旧切换的分区
        // （点 tab 后还没等到新首页，旧分区先回来了），直接丢掉，不走到下面
        // 的 key 核对——那道 key 核对拦不住它，因为 mDisplayedHomeKey 在新首页
        // 到来之前还是旧接口的。
        Integer gen = mSectionGen.get(type.getTypeId());
        if (gen == null || gen.intValue() != mViewModel.getSwitchGen()) return;
        String tag = result.getHomeCacheKey();
        if (!TextUtils.isEmpty(tag) && !tag.equals(mDisplayedHomeKey)) return;
        if (result.getList().isEmpty()) mSectionAdapter.removeSection(type);
        else mSectionAdapter.setSectionItems(type, result.getList());
    }

    private HashMap<String, String> getExtend(Class type) {
        HashMap<String, String> extend = new HashMap<>();
        for (Filter filter : type.getFilters()) if (filter.getInit() != null) extend.put(filter.getKey(), filter.getInit());
        return extend;
    }

    private void setFabVisible() {
        mBinding.top.setVisibility(View.INVISIBLE);
        if (isFocused() && mFocusedType != null && !mFocusedType.getFilters().isEmpty()) mBinding.filter.show();
        else mBinding.filter.setVisibility(View.GONE);
    }

    private void setSourceBar() {
        // 0.1.117：片源条显示当前首页源名。加载中 home 为空时保留上一次显示，不闪空白；
        // 顶栏标题现在是静态“烛龙”，0.1.111 的“烛龙＋空白”问题已不存在。
        // 0.1.158：先按当前显示的那份内容的身份证查源名（和海报是同一个源），
        // 查不到再回退到全局首页 / 上次记下的源名。
        Site home = null;
        if (!TextUtils.isEmpty(mDisplayedHomeKey)) {
            Site shown = VodConfig.get().getSite(mDisplayedHomeKey);
            if (shown != null && !shown.isEmpty() && !TextUtils.isEmpty(shown.getName())) home = shown;
        }
        if (home == null) home = getHome();
        if (TextUtils.isEmpty(home.getName())) {
            // 0.1.147：启动快照（轻量版）。冷启动第一帧配置还没加载完、首页源未知时，
            // 片源条先显示这个接口上次记下的源名，不留空白；配置到了 setSourceBar 会再刷
            // 一次，换成真实的源名，不覆盖新配置。没记过名时仍留空，和原来一样。
            String lastName = lastHomeSiteName();
            if (!TextUtils.isEmpty(lastName)) mBinding.sourceName.setText(getString(R.string.site_source, lastName));
            mBinding.sourceDot.setVisibility(View.GONE);
            return;
        }
        mBinding.sourceName.setText(getString(R.string.site_source, home.getName()));

        // 健康点：与 SiteAdapter.onBindViewHolder 同款逻辑；key 为空（加载中的空 Site）时不查。
        if (home.getKey() == null) {
            mBinding.sourceDot.setVisibility(View.GONE);
            return;
        }
        int grade = CheckStore.getSiteGrade(home.getKey());
        if (grade == SourceChecker.GRADE_NONE) {
            String activeId = ConfigManager.getActiveId();
            if (activeId != null && !activeId.isEmpty()) grade = CheckStore.getSiteGrade(activeId + "|" + home.getKey());
        }
        mBinding.sourceDot.setVisibility(grade == SourceChecker.GRADE_NONE ? View.GONE : View.VISIBLE);
        if (grade != SourceChecker.GRADE_NONE) mBinding.sourceDot.setBackgroundTintList(ColorStateList.valueOf(SourceChecker.gradeColor(grade)));
    }

    /** 0.1.147：这个接口上次记下的首页源名（用户亲手选源时记的，见 ConfigManager.recordLastHomeSite）。 */
    private String lastHomeSiteName() {
        ConfigManager.Sub active = ConfigManager.getActiveSub();
        if (active == null || TextUtils.isEmpty(active.link)) return null;
        return ConfigManager.getLastHomeSiteNameByLink(active.link);
    }

    private void refreshIfaceTabs() {
        refreshIfaceTabs(ConfigManager.getActiveId());
    }

    /** 0.1.149：带指定高亮 id 的版本。点 tab/面板选接口时先用点的 id 刷一次（立刻给反馈，见 onIfaceClick），加载开始/失败的回调再用真实 activeId 刷回来纠正。 */
    private void refreshIfaceTabs(String activeId) {
        if (mIfaceAdapter == null) return;

        // 0.1.124：一行只放前 3 个接口＋全部（第 4 个固定不滚动）。
        List<ConfigManager.Sub> displayed = enabledVodSubs();
        // 0.1.149：当前接口不在前 3 时，把它换进第 3 格显示（前 2 格保持保存顺序）。
        // 以前只取前 3，切到第 4 个及以后的接口时没有一个 tab 的 id 能对上，整行
        // 全不亮（0.1.148 录屏 00:38–00:48）。只换显示，不动保存顺序；拖拽保存
        // 走原来的路（显示顺序即拖拽顺序）。activeId 为空（全部接口）时不换。
        if (displayed.size() > 3 && !TextUtils.isEmpty(activeId)) {
            boolean shown = false;
            for (int i = 0; i < 3; i++) if (displayed.get(i).id.equals(activeId)) { shown = true; break; }
            if (!shown) {
                for (ConfigManager.Sub sub : displayed) {
                    if (sub.id.equals(activeId)) {
                        displayed = new ArrayList<>(displayed.subList(0, 3));
                        displayed.set(2, sub);
                        break;
                    }
                }
            }
        }
        if (displayed.size() > 3) displayed = displayed.subList(0, 3);
        if (mIfaceLayoutManager != null) mIfaceLayoutManager.setSpanCount(displayed.size() + 1);
        mIfaceAdapter.refresh(displayed, activeId);
    }

    /** 启用的点播订阅（按订阅表里的保存顺序——用户拖拽后的顺序）：tab 行与接口面板共用。 */
    private static List<ConfigManager.Sub> enabledVodSubs() {
        List<ConfigManager.Sub> subs = ConfigManager.getSubs(ConfigManager.TAB_VOD);
        List<ConfigManager.Sub> enabled = new ArrayList<>();
        for (ConfigManager.Sub sub : subs) if (sub.enabled) enabled.add(sub);

        // 0.1.123：不再按在线在前、本地在后重排。0.1.96 的分组是为了找在线接口方便，
        // 但它每次读都重排：面板里跨组拖完的顺序一关再开就弹回去，tab 行与面板也对不上。
        // 现在显示顺序就是保存顺序（ConfigManager.saveVodOrder 存的顺序），拖完即所得；
        // 以前拖过存盘的顺序本身已是在线在前，老用户打开看到的顺序不变。
        return enabled;
    }

    @Override
    public void onIfaceClick(ConfigManager.Sub sub) {
        // 0.1.149：点下去先把高亮刷成点的接口（只改 tab 选中态，不改 activeId），
        // 再走切换加载。以前高亮只在加载开始的回调里刷，点在线接口要等配置加载
        // 开始才变色，手感上就是“点了没反应”。加载开始/失败的回调仍会按真实
        // activeId 再刷一次纠正（失败回退时刷回旧接口）。
        refreshIfaceTabs(sub.id);
        // 0.1.146：点的就是当前接口时也重载一次首页（给反馈 + 可重试卡住的加载）。
        // 0.1.145 只刷高亮不重载，首页卡住（比如冷启动转圈 65 秒）时点 tab 纹丝不动，
        // 看起来就是“点了没反应”。现在点下去就转圈重拉，和 OK 一样跟手。
        // 0.1.159：新一次切换开始，世代号 +1（放最前面，之后所有贴上来的内容都带
        // 这次的世代号，上次切换迟到的内容到显示点直接丢掉）。
        mViewModel.beginSwitch();
        if (sub.id.equals(ConfigManager.getActiveId())) {
            // 0.1.154：亲手点 tab 是强制重载，正在跑的加载取消重来（ViewModel 的 force=true）。
            homeContent(true);
            return;
        }
        // 0.1.157：先把目标接口上次首页源的缓存贴上来，点下去立刻是新接口的内容，
        // 不用等配置加载完；随后正常切换加载，新的到了再替换。
        mViewModel.showCachedHomeFor(sub);
        ConfigManager.activateVod(sub, getCallback());
    }

    @Override
    public void onAllClick() {
        IfaceSheetDialog.create().items(enabledVodSubs()).show(this);
    }

    @Override
    public void onIfaceSelected(ConfigManager.Sub sub) {
        if (sub.id.equals(ConfigManager.getActiveId())) return;
        // 0.1.149：同 onIfaceClick，面板里点下去先亮高亮，再走切换。
        refreshIfaceTabs(sub.id);
        // 0.1.159：新一次切换开始，世代号 +1（见 onIfaceClick）。
        mViewModel.beginSwitch();
        // 0.1.157：同上，先贴目标接口的缓存，点下去立刻是新接口的内容。
        mViewModel.showCachedHomeFor(sub);
        ConfigManager.activateVod(sub, getCallback());
    }

    @Override
    public void onAllSelected() {
        if (TextUtils.isEmpty(ConfigManager.getActiveId())) return;
        // 0.1.159：切回“全部”（重载默认配置）也是新一次切换，世代号 +1。
        mViewModel.beginSwitch();
        ConfigManager.setActiveId("");
        ConfigManager.reloadVod(getCallback());
    }

    @Override
    public void onTabOrderChanged(List<ConfigManager.Sub> subs) {
        ConfigManager.saveVodOrder(subs);
    }

    @Override
    public void onIfaceOrderChanged(List<ConfigManager.Sub> subs) {
        ConfigManager.saveVodOrder(subs);

        // 0.1.119：面板里拖完的顺序可能改变 tab 行前 3，当场刷一次。
        refreshIfaceTabs();
    }

    private void onTypeMenu(View view) {
        int count = mAdapter.getItemCount();
        if (count == 0) return;
        String[] items = new String[count];
        for (int i = 0; i < count; i++) items[i] = mAdapter.get(i).getTypeName();
        new MaterialAlertDialogBuilder(requireContext()).setTitle(R.string.home_all_types).setItems(items, (dialog, which) -> onItemClick(which, mAdapter.get(which))).show();
    }

    private Callback getCallback() {
        return new Callback() {
            @Override
            public void start() {
                mAutoFirst = true;
                showProgress();
                // 0.1.126：点 tab 不再立刻 hideContent()。旧首页继续显示（上面只盖一个
                // 小转圈），等新接口数据到了 setAdapter 再整体替换——和 OK影视+ 同款。
                // 以前点下就空白转圈 7–17 秒。
                setSourceBar();

                // 0.1.108：每次加载开始都把 tab 选中态刷成当前 activeId。自动换源/
                // 回退改了 activeId 后不刷，tab 会停在用户点的接口上，而实际已是
                // 另一个接口。
                refreshIfaceTabs();
            }

            @Override
            public void error(String msg) {
                Notify.dismiss();
                Notify.show(msg);
                showContent();

                // 0.1.97：报错后把 tab 选中态刷回真实的 activeId。切换失败时
                // guarded 回调已把 activeId 恢复成旧接口，但 tab 还停在新接口 X
                // 上，不刷就会“tab 是 X、内容是旧接口”。
                refreshIfaceTabs();

                // 0.1.111：报错也是一个加载终态，片源条也要刷一次。静态 load()
                // 的失败分支在调 error() 之前已把快照恢复（vod.home = oldHome），
                // 此时 setSourceBar() 读到的是真实的旧首页源，不用等回退重载成功才纠正。
                setSourceBar();
            }
        };
    }

    private void enterFocused(Class type) {
        exitFocused();
        mFocusedType = type;
        // 0.1.158：进分类页用当前显示的那份内容的首页源（和海报是同一个源），没有才用全局首页。
        String homeKey = !TextUtils.isEmpty(mDisplayedHomeKey) ? mDisplayedHomeKey : getHome().getKey();
        mFocused = FolderFragment.newInstance(homeKey, type, 4);
        getChildFragmentManager().beginTransaction().replace(R.id.focusedContainer, mFocused).commit();
        mBinding.focusedContainer.setVisibility(View.VISIBLE);
        mBinding.sections.setVisibility(View.GONE);
        setFabVisible();
    }

    private void exitFocused() {
        if (mFocused == null) return;
        getChildFragmentManager().beginTransaction().remove(mFocused).commit();
        mFocused = null;
        mFocusedType = null;
        mBinding.focusedContainer.setVisibility(View.GONE);
        mBinding.sections.setVisibility(View.VISIBLE);
        setFabVisible();
    }

    private void onTop(View view) {
        if (isFocused()) mFocused.scrollToTop();
        else mBinding.sections.smoothScrollToPosition(0);
        mBinding.top.setVisibility(View.INVISIBLE);
        if (mBinding.filter.getVisibility() == View.INVISIBLE) mBinding.filter.show();
    }

    private void onFilter(View view) {
        if (isFocused() && mFocused.getFilters() != null && !mFocused.getFilters().isEmpty()) FilterDialog.create().filter(mFocused.getFilters()).show(this);
    }

    private void showProgress() {
        mBinding.progress.getRoot().setVisibility(View.VISIBLE);
    }

    private void hideProgress() {
        mBinding.progress.getRoot().setVisibility(View.GONE);
    }

    private void showContent() {
        mBinding.type.setVisibility(View.VISIBLE);
        mBinding.content.setVisibility(View.VISIBLE);
    }

    private void homeContent() {
        homeContent(false);
    }

    /**
     * @param force true = 用户亲手点 tab 强制重载（取消在跑的加载重来）；
     *              false = 系统触发（冷启动补拉、事件刷新），ViewModel 里同一首页源已有加载在跑时不重来。
     */
    private void homeContent(boolean force) {
        // 0.1.148：拉过就记下来，冷启动补拉（requestHomeIfEmpty）看到就不再补，不重复拉。
        mHomeRequested = true;
        exitFocused();
        showProgress();
        setFabVisible();
        // 0.1.150：新首页源没有缓存可立即显示时，才先清掉界面上旧源的内容（只留转圈），
        // 免得错源海报一直留着（启动时豆瓣海报闪过、切源后旧源内容留 30 秒，都是这个原因）。
        // 0.1.129 只看内存缓存，磁盘读被当成异步的——0.1.141 起磁盘读已是同步的，
        // 这里改成内存或磁盘任一有就不清：磁盘有内容时旧首页留着，等磁盘内容贴上来替换，
        // 不闪空白；两个都没有才清掉转圈。
        // 0.1.126 的“切 tab 不藏旧首页”只在有缓存可立即替换时才成立，没缓存时旧内容是错源的，不能留。
        // 0.1.160：清屏只对当前切换做（见 shouldClearForLoad）。旧切换迟到的加载
        // 不能把当前界面的内容清掉；首页源是空的也不清，空加载只能回空结果。
        if (!mViewModel.hasHomeCache() && shouldClearForLoad()) {
            mAdapter.clear();
            mSectionAdapter.clear();
            mResult = null;
        }
        // 0.1.126：有缓存（内存或磁盘）时这里不先 clear() 两个 adapter。旧首页留着，等新数据到了
        // setAdapter 再整体替换（addAll 现在先清后加）。以前配置加载完、首页数据还没回来
        // 就先清空，又是一段空白。没缓存时上面已经清过了（旧内容是错源的，不能留）。
        mAutoFirst = true;
        mViewModel.homeContent(force);
        // 0.1.147：等首页时把界面层看门狗挂上（15 秒没内容就给提示，见 armHomeWatchdog）。
        armHomeWatchdog();
    }

    // 0.1.160：这次加载是不是当前切换的，清屏只对当前切换做。
    // 首页源是空的（文件夹没扫到源）不清理：空加载只能回空结果，清了只剩空白，
    // 原因由 toast 说（“这个文件夹里没扫到源”）。
    // 当前接口记下的首页源，和正加载的首页源对不上，就是旧切换迟到的加载
    // （HOME 事件晚到、兜底计时晚到），不碰界面，当前内容留着。
    // 没记过（第一次加载）就放行；记下的源被删了、加载换了新源时，不清也只是
    // 旧内容多留一会儿，等新内容到了再换，不会空白。
    private boolean shouldClearForLoad() {
        Site home = getHome();
        if (home == null || home.isEmpty()) return false;
        ConfigManager.Sub active = ConfigManager.getActiveSub();
        if (active == null) return true;
        String recorded = ConfigManager.getLastHomeSiteKey(active.id);
        if (recorded == null) recorded = ConfigManager.getLastHomeSiteKeyByLink(active.link);
        return recorded == null || recorded.equals(home.getKey());
    }

    /**
     * 0.1.148：冷启动补拉（只拉一次）。文件夹接口冷启动时配置在 onCreate 里同步发
     * ConfigEvent.vod()，那时 fragment 还没注册，事件丢了，之后没人再调 homeContent()。
     * 这里在 view 建好后补一次。满足才拉：fragment 还在、界面上没内容、转圈还开着、
     * 之前没拉过、当前接口是本地接口（文件夹/单文件）。本地接口的配置在 onCreate 里
     * 同步加载好（ConfigManager.loadVodOnBoot → activateLocal），到 initView 时已定，
     * 所以不用再等事件；在线接口的事件从后台线程来，注册后能收到，交给事件，不在这里
     * 重复拉。空文件夹也拉——homeContent 会走到终态（空结果/报错），不再无限转圈。
     */
    private void requestHomeIfEmpty() {
        if (!isAdded() || mBinding == null || mAdapter == null) return;
        if (mHomeRequested) return;
        if (mAdapter.getItemCount() > 0) return;
        if (mBinding.progress.getRoot().getVisibility() != View.VISIBLE) return;
        ConfigManager.Sub active = ConfigManager.getActiveSub();
        if (active == null || !(active.isFolder() || active.isFile())) return;
        homeContent();
    }

    public Result getResult() {
        return mResult == null ? new Result() : mResult;
    }

    @Subscribe(threadMode = ThreadMode.MAIN)
    public void onRefreshEvent(RefreshEvent event) {
        switch (event.getType()) {
            case HOME:
                setSourceBar();
                refreshIfaceTabs();
            case SIZE:
                homeContent();
                break;
            case CATEGORY:
                if (isFocused()) mFocused.onRefresh();
                else homeContent();
                break;
        }
    }

    @Subscribe(threadMode = ThreadMode.MAIN)
    public void onStateEvent(StateEvent event) {
        switch (event.type()) {
            case EMPTY:
                hideProgress();
                break;
            case PROGRESS:
                showProgress();
                break;
        }
    }

    @Subscribe(threadMode = ThreadMode.MAIN)
    public void onCastEvent(CastEvent event) {
        ReceiveDialog.create().event(event).show(this);
    }

    @Override
    public void setConfig(Config config) {
        // 0.1.159：换配置也是新一次切换，世代号 +1，旧配置的内容迟到也不上屏。
        mViewModel.beginSwitch();
        VodConfig.load(config, new Callback() {
            @Override
            public void start() {
                mAutoFirst = true;
                showProgress();
                // 0.1.126：同 getCallback，切配置时旧首页继续显示，不先藏起来。
                setSourceBar();
            }

            @Override
            public void error(String msg) {
                Notify.dismiss();
                Notify.show(msg);
                showContent();

                // 0.1.97：同上，报错后把 tab 选中态刷回真实的 activeId。
                refreshIfaceTabs();

                // 0.1.111：同 getCallback，报错后片源条也刷一次（快照已恢复）。
                setSourceBar();
            }
        });
    }

    @Override
    public void setSite(Site item) {
        // 0.1.159：亲手换首页源也是新一次切换（同一接口里换源），世代号 +1，
        // 旧源在飞的内容迟到也不上屏。
        mViewModel.beginSwitch();
        VodConfig.get().setHome(item);
    }

    @Override
    public void onItemClick(int position, Class item) {
        onSectionAllClick(item);
        mAdapter.setSelected(position);
    }

    @Override
    public void setFilter(String key, Value value) {
        if (isFocused()) mFocused.setFilter(key, value);
    }

    @Override
    public void onSectionAllClick(Class type) {
        enterFocused(type);
    }

    @Override
    public void onSectionItemClick(Class type, Vod item) {
        if (item.isAction()) {
            mViewModel.action(getHome().getKey(), item.getAction());
        } else if (item.isFolder()) {
            enterFocused(type);
            mBinding.focusedContainer.post(() -> {
                if (mFocused != null) mFocused.openFolder(item.getId(), getExtend(type));
            });
        } else {
            if (getSite().isIndex()) SearchActivity.start(requireActivity(), item.getName());
            else VideoActivity.start(requireActivity(), getHome().getKey(), item, type.isFolder() ? item.getName() : null);
        }
    }

    @Override
    public boolean onSectionItemLongClick(Class type, Vod item) {
        if (item.isAction() || item.isFolder()) return false;
        SearchActivity.start(requireActivity(), item.getName());
        return true;
    }

    @Override
    public boolean canBack() {
        if (isFocused()) {
            if (mFocused.canBack()) {
                mFocused.goBack();
                return false;
            }
            exitFocused();
            return false;
        }
        return true;
    }

    @Override
    public void onDestroyView() {
        super.onDestroyView();
        // 0.1.147：界面没了，看门狗撤掉，不留野回调。
        disarmHomeWatchdog();
        // 0.1.148：补拉回调也撤掉（view 重建时 initView 会重新排一个）。
        App.removeCallbacks(mRequestHomeIfEmpty);
        EventBus.getDefault().unregister(this);
    }
}
