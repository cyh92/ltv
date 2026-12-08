package com.niuniu.tv;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** 和 TVBox 一样接「android.content.movie.search.Action」广播，转给首页去搜 */
public class SearchReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context c, Intent in) {
        String q = MainActivity.queryOf(in);
        if (q == null) return;
        Intent i = new Intent(c, MainActivity.class);
        i.setAction(Intent.ACTION_SEARCH);
        i.putExtra("query", q);
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        c.startActivity(i);
    }
}
