// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType

private val GROUP_ROW_MIN_HEIGHT = 52.dp
private val CHEVRON_SIZE = 20.dp
private val PROBLEM_DOT = 6.dp

/** The small heading above a group of rows. */
@Composable
fun GroupTitle(text: String, modifier: Modifier = Modifier) {
    Text(
        text = text,
        fontSize = YankType.meta,
        color = LocalYankColors.current.text2,
        modifier = modifier.padding(start = YankSpace.s5, end = YankSpace.s4, top = YankSpace.s5, bottom = YankSpace.s2),
    )
}

/** A rounded white block that holds rows, on the grey page. */
@Composable
fun GroupCard(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    Surface(
        shape = RoundedCornerShape(YankRadius.group),
        color = MaterialTheme.colorScheme.surface,
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = YankSpace.s4),
    ) {
        Column(content = content)
    }
}

/**
 * One row of a group: the title on the left, then an optional value and chevron or any trailing control.
 * A [subtitle] sits under the title; with [subtitleIsProblem] it has a red dot before it.
 * A row with [onClick] is a button; the divider is drawn under every row except the last.
 */
@Composable
fun GroupRow(
    title: String,
    modifier: Modifier = Modifier,
    titleColor: Color = Color.Unspecified,
    value: String? = null,
    subtitle: String? = null,
    subtitleIsProblem: Boolean = false,
    showChevron: Boolean = false,
    divider: Boolean = true,
    onClick: (() -> Unit)? = null,
    trailing: (@Composable () -> Unit)? = null,
) {
    val colors = LocalYankColors.current
    Column(modifier = modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier)
                .heightIn(min = GROUP_ROW_MIN_HEIGHT)
                .padding(horizontal = YankSpace.s4),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(YankSpace.s2),
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = title,
                    fontSize = YankType.body,
                    color = titleColor,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (subtitle != null) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        if (subtitleIsProblem) {
                            Box(modifier = Modifier.size(PROBLEM_DOT).background(colors.bad, CircleShape))
                            Spacer(modifier = Modifier.width(YankSpace.s2))
                        }
                        Text(text = subtitle, fontSize = YankType.meta, color = colors.text2, maxLines = 1)
                    }
                }
            }
            if (!value.isNullOrEmpty()) {
                Text(text = value, fontSize = YankType.body, color = colors.text2, maxLines = 1)
            }
            trailing?.invoke()
            if (showChevron) {
                Icon(
                    imageVector = Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                    contentDescription = null,
                    tint = colors.text2,
                    modifier = Modifier.size(CHEVRON_SIZE),
                )
            }
        }
        if (divider) {
            HorizontalDivider(
                modifier = Modifier.padding(start = YankSpace.s4),
                thickness = YankHairline.width,
                color = colors.line,
            )
        }
    }
}
