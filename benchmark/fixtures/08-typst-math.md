# Typst & LaTeX Math Benchmark Fixture

## LaTeX Equations (MathJax 4)

Inline formula: $\boldsymbol{\alpha} + \boldsymbol{\beta} = \int_0^\infty e^{-x^2}\,dx$.

$$
\mathcal{L}\{f(t)\} = \int_0^\infty e^{-st} f(t)\,dt \tag{1}\label{eq:laplace}
$$

Using equation \eqref{eq:laplace}, consider the matrix identity:

$$
\begin{pmatrix}
\cos\theta & -\sin\theta \\
\sin\theta & \cos\theta
\end{pmatrix}
\begin{pmatrix} x \\ y \end{pmatrix}
=
\begin{pmatrix}
x\cos\theta - y\sin\theta \\
x\sin\theta + y\cos\theta
\end{pmatrix}
$$

## Typst Math Blocks

```typst
$ sum_(k=1)^n k^2 = (n (n + 1) (2n + 1)) / 6 $
```

```typst
$ integral_0^infinity e^(-x^2) dif x = sqrt(pi) / 2 $
```
