$$
\def \ALL {\textbf{all}}
\def \ANY {\textbf{any}}
\def \ONE {\textbf{one}}
\def \SET {\textbf{set}}
\def \GET {\textbf{get}}

\def \oall#1#2{(\ALL \ #1 \ #2)}
\def \oany#1#2{(\ANY \ #1 \ #2)}
\def \oone#1#2{(\ONE \ #1 \ #2)}
\def \oset#1{(\SET \ #1)}
\def \oget#1{(\GET \ #1)}
\def \opass {\textbf{pass}}
\def \ofail {\textbf{fail}}

\def \khalt {\textbf{halt}}
\def \kall#1#2#3{\ALL(#1, #2, #3)}
\def \kany#1#2#3#4{\ANY(#1, #2, #3, #4)}
\def \kone#1#2#3#4{\ONE(#1, #2, #3, #4)}
\def \kconcat#1#2{\textbf{concat}(#1, #2)}
\def \kunion#1#2{\textbf{union}(#1, #2)}
\def \ksetleft#1#2#3#4#5{\textbf{set-left}(#1, #2, #3, #4, #5)}
\def \ksetright#1#2#3#4#5{\textbf{set-right}(#1, #2, #3, #4, #5)}

\def \concatsymbol{\oplus}
\def \unionsymbol{\otimes}
\def \pconcat#1#2{#1 \oplus #2}
\def \punion#1#2{#1 \otimes #2}
\def \kmake#1#2{\textbf{make}_{#1}({#2})}
\def \kmakelist#1{\kmake{\concatsymbol}{#1}}
\def \kmakeset#1{\kmake{\unionsymbol}{#1}}
\def \kmakerightconcat#1#2{\kmakeright{\concatsymbol}{#1}{#2}}
\def \kmakerightunion#1#2{\kmakeright{\unionsymbol}{#1}{#2}}
\def \kmakeright#1#2#3{\textbf{make-right}_{#1}(#2, #3)}
\def \kmakelistright#1#2{\kmakeright{\concatsymbol}{#1}{#2}}
\def \kmakesetright#1#2{\kmakeright{\unionsymbol}{#1}{#2}}

\begin{align*}
v \in& V \\
i, j \in P =& \ [t] \ | \ \pconcat{i}{j} \\
a, b \in M =& \ \{t\} \ | \ \punion{a}{b} \\
r, s, t \in T =& \ V \cup L \\
\sigma[v] \rightarrow t
\end{align*}
\\

\begin{align*}
o \in O = \ & \oall{o_1}{o_2} \\ 
        | \ & \oany{o_1}{o_2} \\ 
        | \ & \oget{t} \\
        | \ & \oset{t} \\
\end{align*} \\
\begin{align*}

\kappa \in \Kappa = \ & \khalt \\ 
                  | \ & \kall{o}{t}{\kappa} \\ 
                  | \ & \kany{o}{t}{\sigma}{\kappa} \\ 
                  | \ & \kone{o}{t}{\sigma}{\kappa} \\ 
                  | \ & \kmakelist{\kappa} \\ 
                  | \ & \kmakeset{\kappa} \\ 
                  | \ & \kmakerightconcat{t}{\kappa} \\ 
                  | \ & \kmakerightunion{t}{\kappa} \\ 
                  | \ & \kconcat{t}{\kappa} \\ 
                  | \ & \ksetleft{s}{t}{i}{j}{\kappa} \\
                  | \ & \ksetright{s}{t}{i}{j}{\kappa} \\
                  | \ & \kunion{t}{\kappa} \\ 
\end{align*} \\
$$

## Transition rules

### $\opass$ rules

$$
\begin{align*}
{\lang \opass, s, \sigma, \kall{o}{t}{\kappa} \rang}
& \longrightarrow
{\lang o, t, \sigma, \kappa \rang}
\\
{\lang \opass, s, \sigma_1, \kany{o}{t}{\sigma_2}{\kappa} \rang}
& \longrightarrow
{\lang o, t, \sigma_2, \kappa \rang}
\\
{\lang \opass, s, \sigma_1, \kone{o}{t}{\sigma_2}{\kappa} \rang}
& \longrightarrow
{\lang o, s, \sigma_1, \kappa \rang}
\\ % Associative monoid transitions
{\lang \opass, t, \sigma, \kmakelist{\kappa} \rang}
& \longrightarrow
{\lang \opass, (t), \sigma, \kappa \rang}
\\
{\lang \opass, i, \sigma, \kmakelistright{s}{\kappa} \rang}
& \longrightarrow
{\lang \oget{s}, i, \sigma, \kconcat{i}{\kappa} \rang}
\\
{\lang \opass, i, \sigma, \kconcat{j}{\kappa} \rang}
& \longrightarrow
{\lang \opass, \pconcat{i}{j}, \sigma, \kappa \rang}
\\
{\lang \opass, r, \sigma, \ksetleft{s}{t}{i}{j}{\kappa} \rang}
& \longrightarrow
{\lang \oset{s}, i, \sigma, \ksetright{s}{t}{i}{j}{\kappa} \rang}
\\
{\lang \opass, t, \sigma, \ksetleft{s}{t}{i}{j}{\kappa} \rang}
& \longrightarrow
{\lang \oset{s}, \pconcat{i}{j}, \sigma, \ksetleft{s}{t}{l}{k}{\kappa} \rang}
\\
{\lang \opass, r, \sigma, \ksetright{s}{t}{i}{\pconcat{j}{k}}{\kappa} \rang}
& \longrightarrow
{\lang \oset{t}, \pconcat{j}{k}, \sigma, \ksetleft{s}{t}{\pconcat{i}{j}}{k}{\kappa} \rang}
\\
{\lang \opass, r, \sigma, \ksetright{s}{t}{i}{j}{\kappa} \rang}
& \longrightarrow
{\lang \oset{t}, j, \sigma, \kappa \rang}
\\ % Commutative monoid transitions
{\lang \opass, a, \sigma, \kmakesetright{s}{\kappa} \rang}
& \longrightarrow
{\lang \oget{s}, a, \sigma, \kunion{a}{\kappa} \rang}
\\
{\lang \opass, a, \sigma, \kunion{b}{\kappa} \rang}
& \longrightarrow
{\lang \opass, \punion{a}{b}, \sigma, \kappa \rang}
\end{align*}
$$


### $\ofail$ rules

$$
\begin{align*}
{\lang \ofail, t_1, \sigma_1, \kany{o}{t_2}{\sigma_2}{\kappa} \rang}
& \longrightarrow
{\lang o, t_2, \sigma_2, \kappa \rang}
\\
{\lang \ofail, t_1, \sigma_1, \kone{o}{t_2}{\sigma_2}{\kappa} \rang}
& \longrightarrow
{\lang o, t_2, \sigma_2, \kappa \rang}
\end{align*}
$$

### $\oall{o_1}{o_2}$ rules

$$
\begin{align*}
{\lang \oall{o_1}{o_2}, t, \sigma, \kappa \rang}
& \longrightarrow
{\lang o_1, t, \sigma, \kall{o_2}{t}{\kappa} \rang}
\end{align*}
$$

### $\oany{o_1}{o_2}$ rules

$$
{\lang \oany{o_1}{o_2}, t, \sigma, \kappa \rang}
\longrightarrow
{\lang o_1, t, \sigma, \kany{o_2}{t}{\sigma}{\kappa} \rang}
$$

### $\oone{o_1}{o_2}$ rules


$$
{\lang \oone{o_1}{o_2}, t, \sigma, \kappa \rang}
\longrightarrow
{\lang o_1, t, \sigma, \kone{o_2}{t}{\sigma}{\kappa} \rang}
$$

### Variables

$$
\begin{align*}
{\lang \oset{v}, t, \sigma[v] \rarr t, \kappa \rang}
& \longrightarrow
{\lang \opass, t, \sigma, \kappa \rang}
\\
{\lang \oset{v}, t, \sigma[v] \rarr \empty, \kappa \rang}
& \longrightarrow
{\lang \opass, t, \sigma[v] \rarr t, \kappa \rang}
\\
{\lang \oset{v}, t, \sigma[v] \rarr s, \kappa \rang}
& \longrightarrow
{\lang \ofail, t, \sigma, \kappa \rang}
\\
{\lang \oget{v}, s, \sigma[v] \rarr t, \kappa \rang}
& \longrightarrow
{\lang \opass, t, \sigma, \kappa \rang}
\\
{\lang \oget{v}, t, \sigma[v] \rarr \empty, \kappa \rang}
& \longrightarrow
{\lang \ofail, t, \sigma, \kappa \rang}
\end{align*}
$$

### Associative monoid

$$
\begin{align*}
{\lang \oget{[t]}, s, \sigma, \kappa \rang}
& \longrightarrow
{\lang \opass, t, \sigma, \kmakelist{\kappa} \rang}
\\
{\lang \oget{\pconcat{s}{t}}, t, \sigma, \kappa \rang}
& \longrightarrow
{\lang \opass, r, \sigma, \kmakeright{s}{\kappa} \rang}
\\
{\lang \oset{[r]}, [t], \sigma, \kappa \rang}
& \longrightarrow
{\lang \oset{r}, t, \sigma, \kappa \rang}
\\
{\lang \oset{\pconcat{s}{t}}, \pconcat{i}{j}, \sigma, \kappa \rang}
& \longrightarrow
{\lang \opass, \pconcat{i}{j}, \sigma, \ksetleft{r}{s}{i}{j}{\kappa} \rang}
\end{align*}
$$

### Commutative monoid

$$
\begin{align*}
{\lang \oget{\{r\}}, s, \sigma, \kappa \rang}
& \longrightarrow
{\lang \oget{r}, s, \sigma, \kmakeset{\kappa} \rang}
\\
{\lang \oget{\punion{r}{s}}, t, \sigma, \kappa \rang}
& \longrightarrow
{\lang \oget{r}, t, \sigma, \kmakerightunion{s}{\kappa} \rang}
\\
{\lang \oset{\punion{r}{s} }, \punion{t}{u}, \sigma, \kappa \rang}
& \longrightarrow
{\lang \oset{r}, \punion{t}{u}, \sigma, \textbf{set-union}(r, s, t, u, \kappa) \rang}
\end{align*}
$$