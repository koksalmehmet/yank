// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.text
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSectionLabel
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.yankCardShadow
import com.thepatientzero.yank.ui.theme.yankPillFocus
import java.util.Locale

private val CHEVRON_SIZE = 20.dp
private val PROBLEM_DOT = 6.dp

@Composable
fun GroupTitle(text: String, modifier: Modifier = Modifier) {
    SectionLabel(
        text = text,
        modifier = modifier.padding(start = YankSpace.s5, end = YankSpace.s4, top = YankSpace.s5, bottom = YankSpace.s2),
    )
}

@Composable
fun SectionLabel(text: String, modifier: Modifier = Modifier) {
    Text(
        text = text.uppercase(Locale.getDefault()),
        style = YankSectionLabel,
        color = LocalYankColors.current.text2,
        modifier = modifier.clearAndSetSemantics { this.text = AnnotatedString(text) },
    )
}

@Composable
fun GroupCard(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    Surface(
        shape = RoundedCornerShape(YankRadius.card),
        color = MaterialTheme.colorScheme.surface,
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = YankSpace.s4)
            .yankCardShadow(),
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
    val rowHeight = YankControlTarget.phoneRow - (if (divider) YankHairline.width else 0.dp)
    Column(modifier = modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier)
                .heightIn(min = rowHeight)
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
                color = colors.divider,
            )
        }
    }
}

@Composable
fun YankChoiceRow(
    selected: Boolean,
    onClick: () -> Unit,
    content: @Composable RowScope.() -> Unit,
) {
    val colors = LocalYankColors.current
    val source = remember { MutableInteractionSource() }
    val focused by source.collectIsFocusedAsState()
    val ink = if (selected) colors.ink else colors.text
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = YankControlTarget.phoneRow)
            .yankPillFocus(focused, colors.highlight)
            .clip(CircleShape)
            .background(if (selected) colors.highlight else Color.Transparent)
            .selectable(
                selected = selected,
                interactionSource = source,
                indication = ripple(color = ink),
                role = Role.RadioButton,
                onClick = onClick,
            )
            .padding(horizontal = YankSpace.s3),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(YankSpace.s3),
    ) {
        CompositionLocalProvider(LocalContentColor provides ink) { content() }
    }
}
