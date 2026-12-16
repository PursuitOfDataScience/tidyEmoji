# Text-emoji mismatch.
#
# Two literatures want the same number. Sarcasm detection uses emoji-text
# sentiment incongruity as a feature; marketing research finds that text-emoji
# mismatch lowers perceived review helpfulness. Neither can get it in R without
# hand-rolling, and both need the *text* score to come from somewhere else --
# tidyEmoji deliberately does not score text.

# Percentile rank on [-1, 1], NA-preserving.
.emoji_rank_scale <- function(x) {
  ok <- !is.na(x)
  out <- rep(NA_real_, length(x))
  if (sum(ok) <= 1L) {
    out[ok] <- 0
    return(out)
  }
  r <- rank(x[ok], ties.method = "average")
  out[ok] <- 2 * (r - 1) / (sum(ok) - 1) - 1
  out
}

.emoji_zscore <- function(x) {
  s <- stats::sd(x, na.rm = TRUE)
  if (is.na(s) || s == 0) return(x - mean(x, na.rm = TRUE))
  (x - mean(x, na.rm = TRUE)) / s
}

.emoji_apply_scale <- function(x, scale) {
  switch(scale,
         none = x,
         rank = .emoji_rank_scale(x),
         zscore = .emoji_zscore(x))
}

# The trailing run of emoji: the glyphs that end the text, ignoring whitespace
# between and after them. A text that does not end in an emoji contributes no
# final glyphs, so it is scored as NA rather than as its mid-sentence emoji.
#
# The run is walked over every span, the components and stray indicators D1
# and D2 set aside included, and only the emoji in it are returned. A swatch
# is not an emoji, but it is not text either, so "great U+1F600 U+1F3FB" still
# ends in the grinning face. An unlisted symbol with U+FE0F (D6) is the text
# it is without the selector, as emoji_ratio() reads it, so it is walked as
# text: "great U+1F600 U+2605 U+FE0F" scored the face as final where
# "great U+1F600 U+2605" scored nothing, for one invisible code point.
.emoji_final_glyphs <- function(v, presentation = "emoji") {
  sp <- .emoji_spans(v, presentation)
  lapply(seq_along(v), function(i) {
    m <- sp$locs[[i]]
    if (!is.null(m) && !is.null(sp$kinds[[i]])) {
      m <- m[sp$kinds[[i]] != .emoji_kind_unlisted, , drop = FALSE]
    }
    if (is.null(m) || nrow(m) == 0L) return(character(0))
    s <- v[[i]]
    # gaps[i] is the text between glyph i - 1 and glyph i; gaps[n + 1] the
    # text after the last glyph. Cutting them one at a time made a row ending
    # in a long emoji run quadratic, since each cut rescanned the string.
    gaps <- .emoji_gaps(s, m)
    blank <- !nzchar(gsub(.emoji_ws1, "", gaps))
    # nothing but whitespace may follow the last emoji
    if (!blank[nrow(m) + 1L]) return(character(0))
    # walk back over the trailing run of emoji separated only by whitespace
    k <- nrow(m)
    while (k > 1L && blank[k]) k <- k - 1L
    run <- seq(k, nrow(m))
    kind <- sp$kinds[[i]]
    if (is.null(kind)) return(.emoji_slice(m[run, , drop = FALSE], s))
    # the emoji of the run: counted spans that fall inside it, so an
    # unrecommended ZWJ sequence there contributes its parts
    cnt <- .emoji_counted(sp, i)
    inside <- cnt$m[, "start"] >= m[run[1L], "start"]
    .emoji_slice(cnt$m[inside, , drop = FALSE], s)
  })
}

.emoji_incongruity_impl <- function(data, text, text_score, method, scale,
                                    where, threshold,
                                    threshold_supplied = FALSE,
                                    presentation = "emoji") {
  method <- .emoji_match_arg(method, c("difference", "sign_flip"), "method")
  presentation <- .emoji_check_presentation(presentation)
  # `threshold` has nothing to do under "sign_flip", which reads the polarity
  # flip rather than the size of the gap, so a call giving both had half of it
  # quietly do nothing. That is the absorbed-argument shape the package
  # refuses elsewhere: emoji_turnover() errors on a `measure` value it cannot
  # honour, and emoji_to_text() on a `wrap` with no placeholder. Here the
  # answer is right rather than wrong, so the proportionate signal is a
  # warning, and only when the caller actually typed the argument -- the
  # default must stay silent under both methods. Checked after match.arg, so
  # an abbreviation like "sign" is caught too.
  if (isTRUE(threshold_supplied) && identical(method, "sign_flip")) {
    warning("`threshold` is ignored when `method = \"sign_flip\"`, which ",
            "flags a polarity flip rather than measuring a gap, so there is ",
            "nothing for a threshold to cut. Drop one of the two.",
            call. = FALSE)
  }
  scale <- .emoji_match_arg(scale, c("none", "rank", "zscore"), "scale")
  where <- .emoji_match_arg(where, c("all", "final"), "where")
  if (!is.numeric(threshold) || length(threshold) != 1L || is.na(threshold)) {
    stop("`threshold` must be a single number.", call. = FALSE)
  }

  v <- .emoji_text_col(data, {{ text }})
  v[is.na(v)] <- ""
  ts <- .emoji_col(data, {{ text_score }}, arg = "text_score")
  if (!is.numeric(ts)) {
    stop("`text_score` must be a numeric column of text sentiment scores. ",
         "tidyEmoji does not score text: produce it with tidytext, ",
         "sentimentr, vader or a model of your choice.", call. = FALSE)
  }
  # An infinite score is not a measurement, and left alone one of them
  # destroys the whole column rather than its own row. `scale = "zscore"`
  # takes sd() of the column, which is NaN once any value is infinite; the
  # degenerate branch then subtracts an infinite mean, so every row comes back
  # Inf or NaN. Measured on 100 rows with a single `Inf`: 0 of the 60 scored
  # rows had a finite gap. Treating a non-finite score as missing keeps the
  # damage on its own row -- which is what NaN already did, since na.rm = TRUE
  # drops it -- and matches how the package treats an unreadable date.
  nonfinite <- !is.na(ts) & !is.finite(ts)
  if (any(nonfinite)) {
    ts <- as.numeric(ts)
    ts[nonfinite] <- NA_real_
    warning(sprintf(
      paste0("%d value%s in `text_score` %s not finite and %s treated as ",
             "missing, so %s row%s scored. Infinite scores otherwise make ",
             "every row's result infinite under `scale = \"zscore\"`."),
      sum(nonfinite), if (sum(nonfinite) == 1L) "" else "s",
      if (sum(nonfinite) == 1L) "is" else "are",
      if (sum(nonfinite) == 1L) "is" else "are",
      if (sum(nonfinite) == 1L) "that" else "those",
      if (sum(nonfinite) == 1L) " is not" else "s are not"
    ), call. = FALSE)
  }

  score <- emoji_sentiment_map()
  lst <- emoji_glyph_list(v, presentation)
  all_glyphs <- unique(unlist(lst, use.names = FALSE))
  key_lookup <- stats::setNames(emoji_key(all_glyphs), all_glyphs)

  # the glyphs actually scored: everything, or only the trailing run. Both the
  # mean and the count come from the same list, so they can never disagree.
  use <- if (where == "final") .emoji_final_glyphs(v, presentation) else lst
  es <- vapply(use, function(g) {
    if (!length(g)) return(NA_real_)
    s <- score[key_lookup[g]]
    if (all(is.na(s))) NA_real_ else mean(s, na.rm = TRUE)
  }, numeric(1))
  n_scored <- vapply(use, function(g) {
    if (!length(g)) return(NA_integer_)
    sum(!is.na(score[key_lookup[g]]))
  }, integer(1))

  # Both sides are scaled over the rows the gap is actually defined on -- the
  # ones carrying an emoji score *and* a text score. Scaling each over its own
  # non-missing set put the two percentiles (or z-scores) on different
  # populations: `text_score` is normally present on every row, while the emoji
  # score is missing wherever a row has no scorable emoji, so the emoji-free
  # rows -- which contribute nothing to the result, their own gap being NA --
  # silently moved the answer for the rows that do.
  #
  # Measured on 100 rows whose emoji sentiment equals their text score exactly,
  # so the true gap is 0 throughout: adding 100 emoji-free rows with higher
  # text scores moved the mean gap to +0.50 on the rank scale and +0.92 on the
  # z-score scale, and made `.emoji_incongruent` flag 54 of the 100 as
  # mismatched. `scale = "none"` was never affected, which is why the defect
  # survived the tests that used it.
  both <- !is.na(es) & !is.na(ts)
  es_s <- rep(NA_real_, length(es))
  ts_s <- rep(NA_real_, length(es))
  if (any(both)) {
    es_s[both] <- .emoji_apply_scale(es[both], scale)
    ts_s[both] <- .emoji_apply_scale(ts[both], scale)
  }
  gap <- es_s - ts_s
  flip <- !is.na(es) & !is.na(ts) & sign(es) != 0 & sign(ts) != 0 &
    sign(es) != sign(ts)
  flip[is.na(es) | is.na(ts)] <- NA

  out <- .emoji_as_tibble(data)
  out$.emoji_n <- as.integer(lengths(lst))
  out$.emoji_n_scored <- n_scored
  out$.emoji_sentiment <- es
  out$.emoji_incongruity <- gap
  out$.emoji_polarity_flip <- flip
  out$.emoji_incongruent <- if (method == "sign_flip") {
    flip
  } else {
    ifelse(is.na(gap), NA, abs(gap) >= threshold)
  }
  out
}


#' Text-emoji sentiment mismatch
#'
#' `emoji_incongruity()` measures the signed gap between the sentiment a row's
#' emoji carry and the sentiment of its text. It is the sarcasm-detection
#' feature the NLP literature keeps rediscovering, and the mismatch variable
#' the marketing literature calls (in)congruence.
#'
#' @section You supply the text score:
#' tidyEmoji deliberately does not score text. `text_score` is a column you
#' produce with \pkg{tidytext} and AFINN or Bing, \pkg{sentimentr},
#' \pkg{vader}, or a transformer -- which keeps the method choice visible in
#' your script instead of buried in this package, and keeps our dependency
#' footprint where it is.
#'
#' Because those methods live on wildly different scales (AFINN runs -5 to 5,
#' VADER -1 to 1, a model's logits on nothing in particular), `scale` has no
#' default: you have to say how the two sides were made comparable.
#' `"rank"` maps both to percentiles on `[-1, 1]` and is the safest choice for
#' cross-method comparison; `"zscore"` standardises both; `"none"` compares the
#' raw numbers, which is only meaningful if your text score already lives on
#' the emoji lexicon's -1 to 1 scale.
#'
#' `"rank"` and `"zscore"` are computed over the rows the comparison is defined
#' on -- those carrying both an emoji score and a `text_score` -- not over the
#' whole corpus. A percentile only means something relative to a population,
#' and the population the gap lives in is the scored subset, so rows with no
#' scorable emoji cannot move the answer for the rows that have one. Subsetting
#' the data to the scored rows before calling therefore gives the same numbers
#' as calling on everything.
#'
#' That invariance is narrow, and it is worth seeing where it stops. Both
#' scalings are *relative*, so a gap's size depends on how many scored rows
#' it was computed over and not only on the two scores. Dropping rows that
#' were never scored changes nothing, because they were never in the
#' population; dropping or adding *scored* rows changes every other row's
#' answer, and so does comparing two corpora of different sizes. The sharpest
#' case is duplicating a scored corpus exactly, which adds no information
#' whatsoever and still multiplies every rank gap by `2 * (n - 1) /
#' (2 * n - 1)`: 0.933 at `n = 8`, 0.995 at `n = 100`, 0.999 at `n = 500`.
#' (`"zscore"` moves the other way, by `sqrt((2 * n - 1) / (2 * (n - 1)))`,
#' because `sd()` divides by `n - 1`.) So compare gaps within one call, and
#' where a number has to travel between corpora use `scale = "none"` with a
#' text score already on the emoji lexicon's -1 to 1 scale.
#'
#' @details
#' `.emoji_incongruity` is `emoji - text` after scaling, so it is positive when
#' the emoji is the more positive of the two. `"sign_flip"` is the categorical
#' version most sarcasm papers use and is computed on the *unscaled* scores,
#' where the sign means something.
#'
#' A row with no scorable emoji gets `NA`, never `0`: a neutral emoji and no
#' emoji at all are different states, and collapsing them silently biases every
#' downstream model. The same applies to a missing `text_score`, and to an
#' infinite one -- a scorer that overflows is reported and treated as missing
#' rather than left to turn every other row's z-score into `Inf`.
#'
#' With `where = "final"` only the run of emoji that ends the text is scored:
#' both the illocutionary-force account of emoji and the P600 evidence on
#' ironic emoji are specifically about sentence-final glyphs. A text whose
#' emoji sit mid-sentence then has nothing eligible to score, so it gets `NA`
#' and `.emoji_n_scored = NA`, while `.emoji_n` still counts every emoji in the
#' row.
#'
#' "Ends the text" is literal: only whitespace may follow the last glyph, so
#' `"great \U0001f602"` has a final run and `"great \U0001f602."` does not --
#' a trailing full stop, bracket or quote mark disqualifies it. The run itself
#' extends back over any glyphs separated from each other by whitespace alone,
#' so `"great \U0001f602 \U0001f60d"` contributes both. If your corpus
#' punctuates after emoji, strip trailing punctuation before scoring, or use
#' `where = "all"`.
#'
#' @inheritParams emoji_summary
#' @param text_score Unquoted numeric column holding the text's own sentiment.
#' @param method `"difference"` (default) for the continuous gap, or
#'   `"sign_flip"` for the categorical polarity-flip feature.
#' @param scale How to make the two scores comparable: `"rank"`, `"zscore"` or
#'   `"none"`. Required -- there is no sensible default. `"rank"` and
#'   `"zscore"` are computed over the rows carrying both an emoji score and a
#'   `text_score`, not over the whole corpus, so rows with no scorable emoji
#'   cannot shift the answer for the rows that have one.
#' @param where `"all"` (default) scores every emoji in the row; `"final"`
#'   scores only the trailing run of emoji that ends the text.
#' @param threshold For `method = "difference"`, the absolute gap at or above
#'   which `.emoji_incongruent` is `TRUE`. Default `1`, a full polarity swing on
#'   the rank scale. `"sign_flip"` has no gap to cut, so supplying both warns
#'   rather than letting half the call do nothing silently. A threshold at or
#'   below `0` flags every scored row, `abs(gap)` never being negative.
#' @return `data`, as a tibble, with added columns `.emoji_n`,
#'   `.emoji_n_scored`, `.emoji_sentiment`, `.emoji_incongruity`,
#'   `.emoji_polarity_flip` and `.emoji_incongruent`.
#'
#'   `.emoji_n_scored` distinguishes the two ways the answer can be missing,
#'   as it does in [emoji_sentiment()]: `0` means the row had emoji that the
#'   lexicon could not score, `NA` that it had no emoji to score. The four
#'   derived columns are `NA` in both cases. Where `text_score` itself is
#'   missing or not finite, the three that compare it with the emoji,
#'   `.emoji_incongruity`, `.emoji_polarity_flip` and `.emoji_incongruent`,
#'   are `NA` as well, and `.emoji_sentiment` is still the emoji's score.
#' @references An emoji centric approach to sarcasm detection in online
#'   discourse. *Scientific Reports* (2025). The influence of emoji meaning
#'   multipleness on perceived online review helpfulness. *Journal of Business
#'   Research* (2022).
#' @seealso [emoji_congruence()] for the same engine under the marketing
#'   framing; [emoji_incongruity_profile()] for which glyphs go against the
#'   grain; [emoji_sentiment()] for the emoji side on its own.
#' @examples
#' df <- data.frame(
#'   text = c("this is wonderful \U0001f621", "awful \U0001f621", "great \U0001f600"),
#'   score = c(0.9, -0.8, 0.7)
#' )
#' emoji_incongruity(df, text, score, scale = "none")
#' emoji_incongruity(df, text, score, scale = "none", method = "sign_flip")
#' @concept text-emoji mismatch
#' @concept sarcasm and irony
#' @export
emoji_incongruity <- function(data, text, text_score,
                              method = c("difference", "sign_flip"),
                              scale, where = c("all", "final"),
                              threshold = 1, presentation = "emoji") {
  if (missing(scale)) {
    stop("`scale` has no default: say how the text score and the emoji score ",
         "were made comparable. Use \"rank\" (both to percentiles, the safest ",
         "cross-method choice), \"zscore\", or \"none\" if your text score is ",
         "already on the -1 to 1 emoji scale.", call. = FALSE)
  }
  .emoji_incongruity_impl(data, {{ text }}, {{ text_score }}, method = method,
                          scale = scale, where = where, threshold = threshold,
                          threshold_supplied = !missing(threshold),
                          presentation = presentation)
}


#' Text-emoji congruence
#'
#' `emoji_congruence()` is [emoji_incongruity()] under the framing used in the
#' marketing and eWOM literature, where the finding is that a *mismatch*
#' between a review's words and its emoji lowers perceived helpfulness and
#' authenticity. Same engine, same columns, plus `.emoji_congruent`.
#'
#' @inheritParams emoji_incongruity
#' @return `data`, as a tibble, with everything [emoji_incongruity()] adds plus
#'   `.emoji_congruent`, the negation of `.emoji_incongruent`.
#' @seealso [emoji_incongruity()].
#' @examples
#' df <- data.frame(
#'   text = c("lovely stay \U0001f600", "terrible room \U0001f600"),
#'   score = c(0.8, -0.9)
#' )
#' emoji_congruence(df, text, score, scale = "none")
#' @concept text-emoji mismatch
#' @concept marketing and reviews
#' @export
emoji_congruence <- function(data, text, text_score,
                             method = c("difference", "sign_flip"),
                             scale, where = c("all", "final"),
                             threshold = 1, presentation = "emoji") {
  if (missing(scale)) {
    stop("`scale` has no default: say how the text score and the emoji score ",
         "were made comparable. Use \"rank\" (both to percentiles, the safest ",
         "cross-method choice), \"zscore\", or \"none\" if your text score is ",
         "already on the -1 to 1 emoji scale.", call. = FALSE)
  }
  out <- .emoji_incongruity_impl(data, {{ text }}, {{ text_score }},
                                 method = method, scale = scale, where = where,
                                 threshold = threshold,
                                 threshold_supplied = !missing(threshold),
                                 presentation = presentation)
  out$.emoji_congruent <- !out$.emoji_incongruent
  out
}


#' Which emoji go against the grain of their text?
#'
#' `emoji_incongruity_profile()` aggregates [emoji_incongruity()] by glyph: for
#' each emoji, how far from its host text's sentiment it typically sits, and how
#' often it appears with the opposite polarity. Those are the candidate irony
#' markers in your corpus.
#'
#' @details
#' Incongruity is a property of a row, so every emoji in a row is credited with
#' that row's gap: every emoji the row was *scored on*, that is. With
#' `where = "final"` that is the trailing run alone, and an emoji earlier in the
#' text played no part in the row's score, so it is neither credited with the
#' gap nor counted in `n`. A glyph that habitually shares a message with a
#' genuinely incongruent one will therefore inherit some of its score; read `n`
#' alongside `flip_rate` before drawing conclusions from a handful of
#' occurrences.
#'
#' Glyphs are canonicalised through the package's codepoint key, so two
#' spellings of one emoji make one row rather than two; see
#' *Which spelling comes back* in [tidyEmoji].
#'
#' @inheritParams emoji_incongruity
#' @param min_n Minimum number of scored occurrences for an emoji to be
#'   reported. Default `5`.
#' @return A tibble with one row per emoji: `emoji`, `name`, `n` (scored
#'   occurrences), `mean_incongruity`, `sd_incongruity`, `n_flips` and
#'   `flip_rate`, sorted by descending `flip_rate`, then descending `n`,
#'   then the glyph, so the order is fully determined. The first key ties
#'   readily: every glyph that never flips scores `0`, and one that always
#'   does scores `1`.
#' @seealso [emoji_incongruity()].
#' @examples
#' df <- data.frame(
#'   text = c("great \U0001f621", "lovely \U0001f621", "awful \U0001f621"),
#'   score = c(0.8, 0.7, -0.9)
#' )
#' emoji_incongruity_profile(df, text, score, scale = "none", min_n = 1)
#' @concept text-emoji mismatch
#' @export
emoji_incongruity_profile <- function(data, text, text_score,
                                      method = c("difference", "sign_flip"),
                                      scale, where = c("all", "final"),
                                      threshold = 1, min_n = 5,
                                      presentation = "emoji") {
  if (missing(scale)) {
    stop("`scale` has no default: say how the text score and the emoji score ",
         "were made comparable. Use \"rank\" (both to percentiles, the safest ",
         "cross-method choice), \"zscore\", or \"none\" if your text score is ",
         "already on the -1 to 1 emoji scale.", call. = FALSE)
  }
  if (!.emoji_is_count(min_n, finite = FALSE)) {
    stop("`min_n` must be a single non-negative whole number.", call. = FALSE)
  }
  .emoji_warn_grouped(data, "emoji_incongruity_profile", "0.4.0")
  scored <- .emoji_incongruity_impl(data, {{ text }}, {{ text_score }},
                                    method = method, scale = scale,
                                    where = where, threshold = threshold,
                                    threshold_supplied = !missing(threshold),
                                    presentation = presentation)
  # Credit each row's gap to the glyphs it was computed from. Under
  # `where = "final"` only the trailing run is scored, and crediting every
  # glyph in the row counted a mid-sentence emoji among the "scored
  # occurrences" in `n`, and gave it the gap, on rows where it had played no
  # part in the score. `where` is already validated by the call above.
  where <- .emoji_match_arg(where, c("all", "final"), "where")
  v <- .emoji_text_col(data, {{ text }})
  v[is.na(v)] <- ""
  presentation <- .emoji_check_presentation(presentation)
  used <- if (where == "final") {
    .emoji_final_glyphs(v, presentation)
  } else {
    emoji_glyph_list(v, presentation)
  }
  lst <- lapply(used, emoji_canonical)
  n_per_row <- lengths(lst)
  glyphs <- unlist(lst, use.names = FALSE)
  gap <- rep(scored$.emoji_incongruity, n_per_row)
  flip <- rep(scored$.emoji_polarity_flip, n_per_row)
  keep <- !is.na(gap)
  glyphs <- glyphs[keep]
  gap <- gap[keep]
  flip <- flip[keep]
  if (!length(glyphs)) {
    return(tibble::tibble(emoji = character(), name = character(),
                          n = integer(), mean_incongruity = numeric(),
                          sd_incongruity = numeric(), n_flips = integer(),
                          flip_rate = numeric()))
  }
  gsplit <- split(seq_along(glyphs), glyphs)
  g <- names(gsplit)
  ref <- emoji_reference()
  n <- vapply(gsplit, length, integer(1), USE.NAMES = FALSE)
  out <- tibble::tibble(
    emoji = g,
    name = ref$name[match(emoji_key(g), ref$key)],
    n = n,
    mean_incongruity = vapply(gsplit, function(i) mean(gap[i]), numeric(1),
                              USE.NAMES = FALSE),
    sd_incongruity = vapply(gsplit,
                            function(i) if (length(i) < 2L) NA_real_ else
                              stats::sd(gap[i]),
                            numeric(1), USE.NAMES = FALSE),
    n_flips = vapply(gsplit, function(i) sum(flip[i], na.rm = TRUE),
                     integer(1), USE.NAMES = FALSE)
  )
  out$flip_rate <- out$n_flips / out$n
  out <- out[out$n >= min_n, , drop = FALSE]
  .emoji_arrange(out, dplyr::desc(flip_rate), dplyr::desc(n), emoji)
}
