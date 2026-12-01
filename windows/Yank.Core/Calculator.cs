// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;

namespace Yank.Core;

public static class Calculator
{
    private const int MaximumExpressionLength = 256;

    private enum Op
    {
        Add,
        Subtract,
        Multiply,
        Divide,
        Remainder,
        Power,
    }

    public static bool TryEvaluate(string text, out string formatted)
    {
        formatted = "";
        var source = text.Trim();
        if (source.Length == 0 || source.Length > MaximumExpressionLength)
        {
            return false;
        }

        if (TryConvert(source, out var converted))
        {
            formatted = Format(converted);
            return true;
        }

        try
        {
            var parser = new Parser(source);
            var value = parser.Parse();
            if (!parser.Finished)
            {
                return false;
            }

            formatted = Format(value);
            return true;
        }
        catch (FormatException)
        {
            return false;
        }
        catch (DivideByZeroException)
        {
            return false;
        }
        catch (OverflowException)
        {
            return false;
        }
    }

    public static string Format(decimal value) =>
        value.ToString("0.############################", CultureInfo.InvariantCulture);

    private static bool TryConvert(string text, out decimal value)
    {
        value = 0;
        var parts = text.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == 4 && parts[2].Equals("in", StringComparison.OrdinalIgnoreCase))
        {
            return Convert(parts[0] + parts[1], parts[3], out value) || Convert(parts[0], parts[1], parts[3], out value);
        }

        if (parts.Length == 3 && parts[1].Equals("in", StringComparison.OrdinalIgnoreCase))
        {
            return SplitNumberUnit(parts[0], out var number, out var unit) && Convert(number, unit, parts[2], out value);
        }

        return false;
    }

    private static bool Convert(string left, string rightUnit, out decimal value)
    {
        value = 0;
        return SplitNumberUnit(left, out var number, out var unit) && Convert(number, unit, rightUnit, out value);
    }

    private static bool Convert(string numberText, string fromUnit, string toUnit, out decimal value)
    {
        value = 0;
        if (!decimal.TryParse(numberText, NumberStyles.Number, CultureInfo.InvariantCulture, out var number))
        {
            return false;
        }

        if (Temperature(fromUnit, out var fromC) && Temperature(toUnit, out var toC))
        {
            var celsius = fromC ? number : (number - 32m) * 5m / 9m;
            value = toC ? celsius : celsius * 9m / 5m + 32m;
            return true;
        }

        if (!Factor(fromUnit, out var from) || !Factor(toUnit, out var to) || from.Dimension != to.Dimension || to.Scale == 0)
        {
            return false;
        }

        value = number * from.Scale / to.Scale;
        return true;
    }

    private static bool SplitNumberUnit(string text, out string number, out string unit)
    {
        var index = 0;
        while (index < text.Length && (char.IsDigit(text[index]) || text[index] is '.' or ','))
        {
            index++;
        }

        number = text[..index].Replace(',', '.');
        unit = text[index..];
        return index > 0 && unit.Length > 0;
    }

    private static bool Temperature(string unit, out bool celsius)
    {
        celsius = false;
        var name = unit.Trim().TrimEnd('°').ToLowerInvariant();
        if (name is "c" or "celsius")
        {
            celsius = true;
            return true;
        }

        return name is "f" or "fahrenheit";
    }

    private static bool Factor(string unit, out (string Dimension, decimal Scale) factor)
    {
        factor = default;
        var name = unit.Trim().ToLowerInvariant();
        (string Dimension, decimal Scale)? found = name switch
        {
            "mm" => ("length", 0.001m),
            "cm" => ("length", 0.01m),
            "m" or "meter" or "metre" or "meters" or "metres" => ("length", 1m),
            "km" => ("length", 1000m),
            "in" or "inch" or "inches" => ("length", 0.0254m),
            "ft" or "foot" or "feet" => ("length", 0.3048m),
            "mi" or "mile" or "miles" => ("length", 1609.344m),
            "mg" => ("mass", 0.001m),
            "g" or "gram" or "grams" => ("mass", 1m),
            "kg" => ("mass", 1000m),
            "oz" => ("mass", 28.349523125m),
            "lb" or "lbs" => ("mass", 453.59237m),
            "ml" => ("volume", 0.001m),
            "l" or "liter" or "litre" => ("volume", 1m),
            "gal" => ("volume", 3.785411784m),
            _ => null,
        };
        if (found is null)
        {
            return false;
        }

        factor = found.Value;
        return true;
    }

    private sealed class Parser
    {
        private readonly string _text;
        private int _index;

        public Parser(string text) => _text = text;

        public bool Finished => Skip() == _text.Length;

        public decimal Parse() => ParseAdd();

        private decimal ParseAdd()
        {
            var value = ParseMul();
            while (true)
            {
                var op = PeekOp();
                if (op is not (Op.Add or Op.Subtract))
                {
                    return value;
                }

                _index++;
                var right = ParseMul();
                value = op == Op.Add ? value + right : value - right;
            }
        }

        private decimal ParseMul()
        {
            var value = ParsePow();
            while (true)
            {
                var op = PeekOp();
                if (op is not (Op.Multiply or Op.Divide or Op.Remainder))
                {
                    return value;
                }

                _index++;
                var right = ParsePow();
                value = op switch
                {
                    Op.Multiply => value * right,
                    Op.Divide => right == 0 ? throw new DivideByZeroException() : value / right,
                    _ => right == 0 ? throw new DivideByZeroException() : value % right,
                };
            }
        }

        private decimal ParsePow()
        {
            var value = ParseUnary();
            if (PeekOp() != Op.Power)
            {
                return value;
            }

            _index++;
            var exponent = ParseUnary();
            return Pow(value, exponent);
        }

        private decimal ParseUnary()
        {
            Skip();
            if (Match('-'))
            {
                return -ParseUnary();
            }

            if (Match('+'))
            {
                return ParseUnary();
            }

            if (Match('('))
            {
                var value = ParseAdd();
                if (!Match(')'))
                {
                    throw new FormatException("A parenthesis is missing.");
                }

                return value;
            }

            return ParseNumber();
        }

        private decimal ParseNumber()
        {
            var start = Skip();
            var sawDigit = false;
            var sawDot = false;
            while (_index < _text.Length)
            {
                var c = _text[_index];
                if (char.IsDigit(c))
                {
                    sawDigit = true;
                    _index++;
                    continue;
                }

                if (c == '.' && !sawDot)
                {
                    sawDot = true;
                    _index++;
                    continue;
                }

                break;
            }

            if (!sawDigit || !decimal.TryParse(_text[start.._index], NumberStyles.Number, CultureInfo.InvariantCulture, out var value))
            {
                throw new FormatException("That is not a number.");
            }

            return value;
        }

        private Op? PeekOp()
        {
            var index = Skip();
            if (index >= _text.Length)
            {
                return null;
            }

            return _text[index] switch
            {
                '+' => Op.Add,
                '-' or '−' => Op.Subtract,
                '*' or '×' => Op.Multiply,
                '/' or '÷' => Op.Divide,
                '%' => Op.Remainder,
                '^' => Op.Power,
                _ => null,
            };
        }

        private bool Match(char expected)
        {
            var index = Skip();
            if (index >= _text.Length || _text[index] != expected)
            {
                return false;
            }

            _index = index + 1;
            return true;
        }

        private int Skip()
        {
            while (_index < _text.Length && char.IsWhiteSpace(_text[_index]))
            {
                _index++;
            }

            return _index;
        }
    }

    private static decimal Pow(decimal value, decimal exponent)
    {
        if (exponent != decimal.Truncate(exponent) || exponent > 12 || exponent < -12)
        {
            throw new FormatException("The power is out of range.");
        }

        var times = (int)Math.Abs(exponent);
        decimal result = 1;
        for (var i = 0; i < times; i++)
        {
            result *= value;
        }

        return exponent < 0 ? result == 0 ? throw new DivideByZeroException() : 1 / result : result;
    }
}
